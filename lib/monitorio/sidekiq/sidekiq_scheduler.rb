# frozen_string_literal: true

module Monitorio
  module Sidekiq
    class SidekiqScheduler
      def self.sync_schedule!
        monitors_payload = []
        ::Sidekiq.get_schedule.each do |_k, v|
          next unless (schedule = v['cron'] || v['every'])

          job_klass = Object.const_get(v['class'])
          opts = job_klass.sidekiq_options
          job_key = opts['monitorio_key'] || opts['cronitor_key'] || v['class']

          if opts.key?('monitorio_enabled')
            next unless opts.fetch('monitorio_enabled', Monitorio.auto_discover_sidekiq)
          elsif opts.key?('cronitor_enabled')
            next unless opts.fetch('cronitor_enabled', Monitorio.auto_discover_sidekiq)
          elsif opts.key?('monitorio_disabled')
            next if opts.fetch('monitorio_disabled', !Monitorio.auto_discover_sidekiq)
          elsif opts.fetch('cronitor_disabled', !Monitorio.auto_discover_sidekiq)
            next
          end

          monitors_payload << { key: job_key.to_s, schedule: schedule, platform: 'sidekiq', type: 'job' }
        end

        Monitorio::Monitor.put(monitors: monitors_payload)
      rescue Monitorio::Error => e
        logger = defined?(::Sidekiq) && ::Sidekiq.respond_to?(:logger) ? ::Sidekiq.logger : Monitorio.logger
        logger&.error("[monitorio] error during #{name}.#{__method__}: #{e}")
      end
    end
  end
end
