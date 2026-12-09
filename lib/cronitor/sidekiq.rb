# frozen_string_literal: true

require 'cronitor'

begin
  require 'sidekiq' unless defined?(::Sidekiq)
rescue LoadError
  nil
end

module Cronitor
  module Sidekiq
    ACTIVE_KEY = :__cronitor_sidekiq_active

    @auto_enable = true
    @auto_installed = false

    class << self
      def auto_enable
        @auto_enable
      end

      def auto_enable=(value)
        @auto_enable = !!value
        if @auto_enable
          install! if defined?(::Sidekiq)
        else
          uninstall!
        end
      end

      def active_in_current_thread?
        Thread.current[ACTIVE_KEY] == true
      end

      def install!
        return unless auto_enable
        return unless defined?(::Sidekiq) && ::Sidekiq.respond_to?(:configure_server)

        ::Sidekiq.configure_server do |config|
          config.server_middleware do |chain|
            unless chain.exists?(ServerMiddleware)
              chain.add(ServerMiddleware)
              @auto_installed = true
            end
          end
        end
      rescue StandardError => e
        Cronitor.log_internal(:warn, "Cronitor could not register Sidekiq server middleware: #{e}")
      end

      def uninstall!
        return unless @auto_installed
        return unless defined?(::Sidekiq) && ::Sidekiq.respond_to?(:configure_server)

        ::Sidekiq.configure_server do |config|
          config.server_middleware do |chain|
            chain.remove(ServerMiddleware)
          end
        end
        @auto_installed = false
      rescue StandardError => e
        Cronitor.log_internal(:warn, "Cronitor could not unregister Sidekiq server middleware: #{e}")
      end

      def middleware_registered?
        return false unless defined?(::Sidekiq)

        found = false
        if ::Sidekiq.respond_to?(:configure_server)
          ::Sidekiq.configure_server do |config|
            config.server_middleware do |chain|
              found = chain.exists?(ServerMiddleware)
            end
          end
        end
        return true if found

        if ::Sidekiq.respond_to?(:default_configuration) &&
           ::Sidekiq.default_configuration.respond_to?(:server_middleware)
          return ::Sidekiq.default_configuration.server_middleware.exists?(ServerMiddleware)
        end

        @auto_installed == true
      rescue StandardError
        @auto_installed == true
      end

      def reset_state_for_test!
        @auto_installed = false
        @auto_enable = true
      end
    end

    class ServerMiddleware
      attr_accessor :config

      def call(_worker, job_payload, queue)
        monitored = should_ping?(job_payload)
        series = monitored ? Time.now.to_f : nil
        ping(job_payload: job_payload, state: 'run', series: series) if monitored

        previous_active = Thread.current[ACTIVE_KEY]
        Thread.current[ACTIVE_KEY] = true
        previous_job = nil
        previous_job = Capture.bind_job(job_key(job_payload), series, cronitor(job_payload).env) if monitored

        begin
          result = Cronitor.with_scope do |scope|
            prepare_scope(scope, job_payload, queue)
            begin
              yield
            rescue Exception => e # rubocop:disable Lint/RescueException
              raise if e.is_a?(SystemExit) || e.is_a?(SignalException)

              ping(job_payload: job_payload, state: 'fail', message: e.to_s, series: series) if monitored
              capture_error(job_payload, e)
              raise
            end
          end
        ensure
          Capture.unbind_job(previous_job) if monitored
          Thread.current[ACTIVE_KEY] = previous_active
        end

        ping(job_payload: job_payload, state: 'complete', series: series) if monitored
        result
      end

      private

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
          'args' => Filtering.filter_and_truncate(job_payload['args']),
          'jid' => job_payload['jid'],
          'queue' => queue || job_payload['queue'],
          'retry' => job_payload['retry'],
          'retry_count' => job_payload['retry_count'],
          'created_at' => job_payload['created_at'],
          'enqueued_at' => job_payload['enqueued_at']
        }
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
        api_key = cronitor(job_payload).api_key
        !api_key.nil? && !api_key.to_s.strip.empty? && !cronitor_disabled?(job_payload)
      end
    end
  end
end

require 'cronitor/sidekiq/sidekiq_scheduler' if defined?(::SidekiqScheduler)
require 'cronitor/sidekiq/periodic_jobs' if defined?(::Sidekiq::Periodic)

Cronitor::Sidekiq.install! if defined?(::Sidekiq)
