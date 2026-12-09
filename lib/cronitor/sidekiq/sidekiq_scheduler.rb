# frozen_string_literal: true

module Cronitor
  module Sidekiq
    class SidekiqScheduler
      def self.sync_schedule!
        monitors_payload = []
        ::Sidekiq.get_schedule.each do |_k, v|
          next unless (schedule = v['cron'] || v['every'])

          job_klass = Object.const_get(v['class'])
          job_key = job_klass.sidekiq_options.fetch('cronitor_key', v['class'])

          if job_klass.sidekiq_options.key?('cronitor_enabled')
            next unless job_klass.sidekiq_options.fetch('cronitor_enabled', Cronitor.auto_discover_sidekiq)
          elsif job_klass.sidekiq_options.fetch('cronitor_disabled', !Cronitor.auto_discover_sidekiq)
            next
          end

          monitors_payload << { key: job_key.to_s, schedule: schedule, platform: 'sidekiq', type: 'job' }
        end

        Cronitor::Monitor.put(monitors: monitors_payload)
      rescue Cronitor::Error => e
        logger = defined?(::Sidekiq) && ::Sidekiq.respond_to?(:logger) ? ::Sidekiq.logger : Cronitor.logger
        logger&.error("[cronitor] error during #{name}.#{__method__}: #{e}")
      end
    end
  end
end
