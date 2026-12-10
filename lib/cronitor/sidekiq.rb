# frozen_string_literal: true

require 'cronitor'

begin
  require 'sidekiq' unless defined?(::Sidekiq)
rescue LoadError
  nil
end

module Cronitor
  module Sidekiq
    @auto_enable = true if @auto_enable.nil?
    @auto_installed = false if @auto_installed.nil?
    @auto_installed_entry = nil if @auto_installed_entry.nil?
    @configure_server_registered = false if @configure_server_registered.nil?

    class << self
      def install!
        return unless auto_enable
        return unless defined?(::Sidekiq)

        if sidekiq_server?
          chain = live_server_middleware_chain
          if chain && chain.respond_to?(:exists?)
            add_to_chain(chain)
            return
          end
        end

        return unless ::Sidekiq.respond_to?(:configure_server)
        return if @configure_server_registered

        @configure_server_registered = true
        ::Sidekiq.configure_server do |config|
          next unless auto_enable

          config.server_middleware do |server_chain|
            next unless auto_enable

            add_to_chain(server_chain)
          end
        end
      rescue StandardError => e
        Cronitor.log_internal(:warn, "Cronitor could not register Sidekiq server middleware: #{e}")
      end

      def uninstall!
        return unless @auto_installed
        return unless defined?(::Sidekiq)

        chain = live_server_middleware_chain
        if chain && chain.respond_to?(:remove)
          remove_from_chain_if_auto_installed(chain)
          return
        end

        return unless ::Sidekiq.respond_to?(:configure_server)

        ::Sidekiq.configure_server do |config|
          config.server_middleware do |c|
            remove_from_chain_if_auto_installed(c)
          end
        end
      rescue StandardError => e
        Cronitor.log_internal(:warn, "Cronitor could not unregister Sidekiq server middleware: #{e}")
      end

      def middleware_registered?
        return false unless defined?(::Sidekiq)
        return false unless defined?(ServerMiddleware)

        chain = live_server_middleware_chain
        if chain && chain.respond_to?(:exists?)
          return true if chain.exists?(ServerMiddleware)
          return true if chain_contains_cronitor_subclass?(chain)

          return false
        end

        @auto_installed == true
      rescue StandardError
        @auto_installed == true
      end

      # True when ServerMiddleware is in the chain only because Cronitor::Sidekiq put it there. False
      # when the application added it (again) itself.
      def auto_installed_only?(config = nil)
        return false unless @auto_installed

        chain = live_server_middleware_chain(config)
        return true if chain.nil? || @auto_installed_entry.nil?

        entry = find_chain_entry(chain, ServerMiddleware)
        entry.nil? || entry.equal?(@auto_installed_entry)
      rescue StandardError
        true
      end

      def live_server_middleware_chain(config = nil)
        if config && config.respond_to?(:server_middleware)
          chain = config.server_middleware
          return chain if chain && chain.respond_to?(:entries)
        end
        return nil unless defined?(::Sidekiq)

        if ::Sidekiq.respond_to?(:default_configuration)
          default_cfg = ::Sidekiq.default_configuration
          if default_cfg && default_cfg.respond_to?(:server_middleware)
            chain = default_cfg.server_middleware
            return chain if chain && chain.respond_to?(:entries)
          end
        end

        if ::Sidekiq.respond_to?(:server_middleware)
          chain = ::Sidekiq.server_middleware
          return chain if chain && chain.respond_to?(:entries)
        end

        nil
      rescue StandardError
        nil
      end

      def reset_state_for_test!
        @auto_installed = false
        @auto_installed_entry = nil
        @configure_server_registered = false
        @auto_enable = true
      end

      private

      def sidekiq_server?
        defined?(::Sidekiq) && ::Sidekiq.respond_to?(:server?) && !!::Sidekiq.server?
      rescue StandardError
        false
      end

      def add_to_chain(chain)
        return if chain.exists?(ServerMiddleware)

        chain.add(ServerMiddleware)
        @auto_installed = true
        @auto_installed_entry = find_chain_entry(chain, ServerMiddleware)
      end

      def remove_from_chain_if_auto_installed(chain)
        return unless chain && chain.respond_to?(:remove)

        current_entry = find_chain_entry(chain, ServerMiddleware)
        return if current_entry.nil?
        return if @auto_installed_entry && !current_entry.equal?(@auto_installed_entry)

        chain.remove(ServerMiddleware)
        @auto_installed = false
        @auto_installed_entry = nil
      end

      def find_chain_entry(chain, klass)
        return nil unless chain.respond_to?(:entries)

        chain.entries.find do |entry|
          entry_klass = entry.respond_to?(:klass) ? entry.klass : entry
          entry_klass == klass
        end
      end

      def chain_contains_cronitor_subclass?(chain)
        return false unless chain.respond_to?(:entries)

        chain.entries.any? do |entry|
          entry_klass = entry.respond_to?(:klass) ? entry.klass : entry
          entry_klass.is_a?(Class) && entry_klass < ServerMiddleware
        end
      rescue StandardError
        false
      end
    end

    class ServerMiddleware
      attr_accessor :config

      def call(_worker, job_payload, queue)
        return yield if subclass_in_chain?
        return yield if dormant?

        legacy_present = legacy_middleware_in_chain?
        monitored = should_ping?(job_payload)
        send_pings = monitored && !legacy_present
        # The legacy sidekiq-cronitor middleware pings without a series. A series tag on the event would
        # then match no ping, so the event gets one only when this middleware sends the pings.
        series = send_pings ? Time.now.to_f : nil
        invoke_ping(job_payload: job_payload, state: 'run', series: series) if send_pings

        previous_active = Thread.current[ACTIVE_KEY]
        Thread.current[ACTIVE_KEY] = true
        previous_job = nil
        previous_job = Capture.bind_job(job_key(job_payload), series, cronitor(job_payload).env) if monitored

        begin
          result = Cronitor.with_scope do |scope|
            prepare_scope(scope, job_payload, queue)
            begin
              yield
            rescue StandardError => e
              if send_pings
                invoke_ping(job_payload: job_payload, state: 'fail', message: Filtering.scrub_ping_message(e), series: series)
              end
              capture_error(job_payload, e)
              raise
            end
          end
        ensure
          Capture.unbind_job(previous_job) if monitored
          Thread.current[ACTIVE_KEY] = previous_active
        end

        invoke_ping(job_payload: job_payload, state: 'complete', series: series) if send_pings
        result
      end

      private

      # The middleware that Cronitor::Sidekiq registers by itself does nothing until an ingest key is
      # set: no pings, no monitors, no scope. An application with only an API key keeps the behavior
      # of cronitor 6.0.0. An application that adds the middleware itself gets pings with only an API key.
      def dormant?
        return false if Cronitor.ingest_key_configured?

        instance_of?(ServerMiddleware) && Cronitor::Sidekiq.auto_installed_only?(config)
      end

      def subclass_in_chain?
        other_chain_classes.any? do |klass|
          klass < ServerMiddleware && (self.class == ServerMiddleware || klass < self.class)
        end
      rescue StandardError
        false
      end

      def legacy_middleware_in_chain?
        legacy_class = defined?(::Sidekiq::Cronitor::ServerMiddleware) ? ::Sidekiq::Cronitor::ServerMiddleware : nil
        legacy_is_distinct = legacy_class.is_a?(Class) && !(legacy_class <= ServerMiddleware)

        other_chain_classes.any? do |klass|
          next false if klass <= ServerMiddleware

          (legacy_is_distinct && klass <= legacy_class) || klass.name == 'Sidekiq::Cronitor::ServerMiddleware'
        end
      rescue StandardError
        false
      end

      def other_chain_classes
        chain = Cronitor::Sidekiq.live_server_middleware_chain(config)
        return [] unless chain && chain.respond_to?(:entries)

        entries = chain.entries
        return [] unless entries.is_a?(Array)

        entries.each_with_object([]) do |entry, result|
          klass = entry.respond_to?(:klass) ? entry.klass : entry
          next unless klass.is_a?(Class)
          next if klass == self.class

          result << klass
        end
      end

      def invoke_ping(job_payload:, state:, message: nil, series: nil)
        if ping_accepts_series?
          ping(job_payload: job_payload, state: state, message: message, series: series)
        else
          ping(job_payload: job_payload, state: state, message: message)
        end
      end

      def ping_accepts_series?
        return @ping_accepts_series unless @ping_accepts_series.nil?

        params = method(:ping).parameters
        @ping_accepts_series = params.any? do |type, name|
          type == :keyrest || ((type == :key || type == :keyreq) && name == :series)
        end
      rescue StandardError
        true
      end

      def prepare_scope(scope, job_payload, queue)
        scope.clear_breadcrumbs
        wrapped_class = job_payload['wrapped'] || job_payload['class']
        scope.transaction = "Sidekiq/#{wrapped_class}" unless wrapped_class.nil? || wrapped_class.to_s.empty?
        scope.set_context('sidekiq', build_context(job_payload, queue))

        tags = {}
        tags['jid'] = job_payload['jid'] unless job_payload['jid'].nil? || job_payload['jid'].to_s.empty?
        queue_name = queue || job_payload['queue']
        tags['queue'] = queue_name unless queue_name.nil? || queue_name.to_s.empty?
        scope.set_tags(tags) unless tags.empty?
      rescue StandardError => e
        Cronitor.log_internal(:warn, "Cronitor could not prepare Sidekiq scope: #{e}")
      end

      def build_context(job_payload, queue)
        ctx = {
          'class' => job_payload['class'],
          'jid' => job_payload['jid'],
          'queue' => queue || job_payload['queue'],
          'retry' => job_payload['retry'],
          'retry_count' => job_payload['retry_count'],
          'created_at' => job_payload['created_at'],
          'enqueued_at' => job_payload['enqueued_at']
        }
        if Cronitor.send_default_pii
          ctx['args'] = Filtering.filter_and_truncate(job_payload['args'])
        else
          ctx['arg_types'] = Filtering.argument_types(job_payload['args'])
        end
        ctx['wrapped'] = job_payload['wrapped'] if job_payload['wrapped']
        ctx['error_class'] = job_payload['error_class'] if job_payload['error_class']
        ctx.compact
      rescue StandardError
        {}
      end

      def cronitor(job_payload)
        Cronitor::Monitor.new(job_key(job_payload))
      end

      def cronitor_disabled?(job_payload)
        if job_payload.key?('cronitor_enabled')
          !job_payload.fetch('cronitor_enabled', Cronitor.auto_discover_sidekiq)
        else
          job_payload.fetch('cronitor_disabled', options(job_payload).fetch('disabled', !Cronitor.auto_discover_sidekiq))
        end
      end

      def job_key(job_payload)
        job_payload['cronitor_key'] || options(job_payload)['key'] || job_payload['class']
      end

      def options(job_payload)
        opts = job_payload['cronitor']
        opts.is_a?(Hash) ? opts : {}
      end

      def sidekiq_logger
        if defined?(::Sidekiq) && ::Sidekiq.respond_to?(:logger) && ::Sidekiq.logger
          ::Sidekiq.logger
        else
          Cronitor.logger
        end
      end

      def ping(job_payload:, state:, message: nil, series: nil)
        return unless should_ping?(job_payload)

        sidekiq_logger&.debug("[cronitor] ping: worker=#{job_key(job_payload)} state=#{state} message=#{message}")

        params = { state: state, message: message }
        params[:series] = series unless series.nil?
        cronitor(job_payload).ping(params)
      rescue Cronitor::Error => e
        sidekiq_logger&.error("[cronitor] error during ping: worker=#{job_key(job_payload)} error=#{e.message}")
      rescue StandardError => e
        sidekiq_logger&.error("[cronitor] unexpected error: worker=#{job_key(job_payload)} error=#{e.message}")
        sidekiq_logger&.error(e.backtrace.first) if e.backtrace && e.backtrace.first
      end

      def capture_error(job_payload, error)
        return unless Cronitor.capture_exceptions && Cronitor.ingest_key_configured?
        return if Capture.captured?(error)
        return if Cronitor.excluded_exception?(error)

        Capture._capture_exception(error, mechanism: 'sidekiq', handled: false)
      rescue StandardError => e
        sidekiq_logger&.error("[cronitor] error during capture: worker=#{job_key(job_payload)} error=#{e.message}")
      end

      def should_ping?(job_payload)
        !cronitor(job_payload).api_key.nil? && !cronitor_disabled?(job_payload)
      end
    end
  end
end

require 'cronitor/sidekiq/sidekiq_scheduler' if defined?(::SidekiqScheduler)
require 'cronitor/sidekiq/periodic_jobs' if defined?(::Sidekiq::Periodic)

Cronitor::Sidekiq.install! if defined?(::Sidekiq)
