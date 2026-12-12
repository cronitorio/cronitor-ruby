# frozen_string_literal: true

module Monitorio
  module Sidekiq
    class PeriodicJobs
      def self.sync_schedule!
        monitors_payload = []
        loops = ::Sidekiq::Periodic::LoopSet.new
        loops.each do |lop|
          if option_present?(lop, 'monitorio_enabled')
            next unless fetch_option(lop, 'monitorio_enabled', Monitorio.auto_discover_sidekiq)
          elsif option_present?(lop, 'cronitor_enabled')
            next unless fetch_option(lop, 'cronitor_enabled', Monitorio.auto_discover_sidekiq)
          elsif option_present?(lop, 'monitorio_disabled')
            next if fetch_option(lop, 'monitorio_disabled', !Monitorio.auto_discover_sidekiq)
          elsif fetch_option(lop, 'cronitor_disabled', !Monitorio.auto_discover_sidekiq)
            next
          end

          monitors_payload << {
            key: fetch_option(lop, 'monitorio_key') || fetch_option(lop, 'cronitor_key') || lop.klass.to_s,
            group: fetch_option(lop, 'monitorio_group') || fetch_option(lop, 'cronitor_group'),
            grace_seconds: (fetch_option(lop, 'monitorio_grace_seconds') ||
                            fetch_option(lop, 'cronitor_grace_seconds'))&.to_i,
            schedule: lop.schedule,
            timezone: lop.tz_name || (Time.respond_to?(:zone) && Time.zone && Time.zone.tzinfo.name) || nil,
            metadata: lop.options.to_s,
            platform: 'sidekiq',
            type: 'job'
          }.compact
        end

        Monitorio::Monitor.put(monitors: monitors_payload)
      rescue Monitorio::Error => e
        logger = defined?(::Sidekiq) && ::Sidekiq.respond_to?(:logger) ? ::Sidekiq.logger : Monitorio.logger
        logger&.error("[monitorio] error during #{name}.#{__method__}: #{e}")
      end

      def self.parsed_options(lop)
        if lop.options.is_a?(String)
          JSON.parse(lop.options)
        else
          lop.options
        end
      end

      def self.option_present?(lop, key)
        parsed_options(lop).key?(key) || Object.const_get(lop.klass).sidekiq_options.key?(key)
      end

      def self.fetch_option(lop, key, default = nil)
        parsed_options(lop).fetch(key, default) ||
          Object.const_get(lop.klass).sidekiq_options.fetch(key, default)
      end
    end
  end
end
