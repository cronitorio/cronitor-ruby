# frozen_string_literal: true

require 'monitorio'
require 'monitorio/rack'

module Monitorio
  module Rails
    MAX_SQL_LENGTH = 4096

    class << self
      def controller_transaction_from_env(env)
        return nil unless env.is_a?(Hash)

        params = env['action_dispatch.request.parameters']
        action = params.is_a?(Hash) ? params['action'] : nil
        return nil if action.nil? || action.to_s.empty?

        controller_instance = env['action_controller.instance']
        if controller_instance && controller_instance.class.name
          return "#{controller_instance.class.name}##{action}"
        end

        raw_controller = params['controller']
        return nil if raw_controller.nil? || raw_controller.to_s.empty?

        formatted = raw_controller.to_s.split('/').map do |part|
          part.split('_').map(&:capitalize).join
        end.join('::')
        "#{formatted}Controller##{action}"
      rescue StandardError
        nil
      end

      def apply_client_ip_if_needed(scope, env)
        return unless Monitorio.send_default_pii

        current_user = scope.user
        return if current_user.key?('ip_address')

        ip = Monitorio::Rack.extract_client_ip(env)
        scope.set_user(current_user.merge('ip_address' => ip)) if ip
      rescue StandardError
        nil
      end

      # The exception to send for an exception that Rails raised or reported. For an error in a
      # view this is the exception that ActionView::Template::Error wraps: Rails versions differ in
      # which of the two they hand over, and one failure must give one event of one type.
      def reported_exception(exception)
        Monitorio.unwrap_rails_wrapper_exception(exception)
      rescue StandardError
        exception
      end

      def register_error_subscriber!
        return if @error_subscriber_registered
        return unless defined?(::Rails) && ::Rails.respond_to?(:error)

        reporter = ::Rails.error
        return unless reporter && reporter.respond_to?(:subscribe)

        @error_subscriber = ErrorSubscriber.new
        reporter.subscribe(@error_subscriber)
        @error_subscriber_registered = true
      rescue StandardError => e
        Monitorio.logger&.warn("Monitorio could not subscribe to Rails.error: #{e}")
      end

      def reset_subscribers_for_test!
        @error_subscriber_registered = false
        @error_subscriber = nil
      end
    end

    class CaptureExceptions < Monitorio::Rack::CaptureExceptions
      private

      def mechanism_type
        'rails'
      end

      def check_rails_status?
        true
      end

      def resolved_transaction(env)
        Monitorio::Rails.controller_transaction_from_env(env) || super
      end

      def collect_exception(env, response)
        return nil unless env.is_a?(Hash)

        rails_exc = env['action_dispatch.exception'] || env['monitorio.rescued_exception']
        return rails_exc if rails_exc.is_a?(Exception)

        super
      end

      def capture_if_eligible(exception)
        super(Monitorio::Rails.reported_exception(exception))
      end
    end

    class RescuedExceptionInterceptor
      def initialize(app)
        @app = app
      end

      def call(env)
        @app.call(env)
      rescue Exception => e # rubocop:disable Lint/RescueException
        raise if e.is_a?(SystemExit) || e.is_a?(SignalException)

        capture_rescued(e, env)
        raise
      end

      private

      def capture_rescued(raised, env)
        env['monitorio.rescued_exception'] = raised if env.is_a?(Hash)
        return unless Monitorio.capture_exceptions && Monitorio.ingest_key_configured?

        exception = Monitorio::Rails.reported_exception(raised)
        return if Capture.captured?(exception)
        return if Monitorio.excluded_exception?(exception, check_rails_status: true)

        scope = Scope.current
        txn = Monitorio::Rails.controller_transaction_from_env(env)
        scope.transaction = txn if txn && !txn.empty? && (scope.transaction.nil? || scope.transaction.start_with?('/'))
        Monitorio::Rails.apply_client_ip_if_needed(scope, env)

        Capture._capture_exception(exception, mechanism: 'rails', handled: false)
      rescue StandardError => e
        Monitorio.logger&.warn("Monitorio could not capture rescued Rails exception: #{e}")
        nil
      end
    end

    module ControllerTransaction
      def self.included(base)
        base.prepend_around_action(:monitorio_set_transaction) if base.respond_to?(:prepend_around_action)
      end

      private

      def monitorio_set_transaction
        if Monitorio.ingest_key_configured?
          begin
            Scope.current.transaction = "#{self.class.name}##{action_name}"
          rescue StandardError
            nil
          end
        end
        yield
      end
    end

    module Notifications
      EVENTS = %w[
        process_action.action_controller
        sql.active_record
        perform.active_job
        render_template.action_view
      ].freeze

      @subscribers = []
      @mutex = Mutex.new

      class << self
        def subscribe!
          return unless defined?(::ActiveSupport::Notifications)

          @mutex.synchronize do
            return unless @subscribers.empty?

            EVENTS.each do |event_name|
              @subscribers << ::ActiveSupport::Notifications.subscribe(event_name) do |name, started, _finished, _id, payload|
                record_event(name, started, payload)
              end
            end
          end
        rescue StandardError => e
          Monitorio.logger&.warn("Monitorio could not subscribe to ActiveSupport::Notifications: #{e}")
        end

        def unsubscribe!
          return unless defined?(::ActiveSupport::Notifications)

          @mutex.synchronize do
            @subscribers.each { |sub| ::ActiveSupport::Notifications.unsubscribe(sub) }
            @subscribers.clear
          end
        rescue StandardError
          nil
        end

        def record_event(name, started, payload)
          return unless Monitorio.ingest_key_configured?
          return if Monitorio.breadcrumbs_logger.empty? || Monitorio.max_breadcrumbs <= 0
          return unless payload.is_a?(Hash)

          data = case name
                 when 'process_action.action_controller'
                   controller_data(payload)
                 when 'sql.active_record'
                   sql_data(payload)
                 when 'perform.active_job'
                   active_job_data(payload)
                 when 'render_template.action_view'
                   template_data(payload)
                 end
          return if data.nil?

          Scope.current.add_breadcrumb(
            nil,
            category: name,
            data: data,
            timestamp: started
          )
        rescue StandardError
          nil
        end

        private

        def controller_data(payload)
          data = {}
          data['controller'] = payload[:controller].to_s if payload[:controller]
          data['action'] = payload[:action].to_s if payload[:action]
          data['status'] = payload[:status] unless payload[:status].nil?
          data['method'] = payload[:method].to_s if payload[:method]
          if payload[:path]
            filtered_path = Filtering.filter_path(payload[:path].to_s)
            data['path'] = filtered_path if filtered_path
          end
          data.empty? ? nil : data
        end

        def sql_data(payload)
          return nil if payload[:name].to_s == 'SCHEMA'

          data = {}
          data['name'] = payload[:name].to_s if payload[:name]
          data['sql'] = Filtering.mask_sql_literals(Filtering.truncate(payload[:sql].to_s, MAX_SQL_LENGTH)) if payload[:sql]
          data.empty? ? nil : data
        end

        def active_job_data(payload)
          job = payload[:job]
          return {} unless job

          data = {}
          data['job_class'] = job.class.name if job.class.name
          data['job_id'] = job.job_id if job.respond_to?(:job_id) && job.job_id
          data['queue_name'] = job.queue_name if job.respond_to?(:queue_name) && job.queue_name
          data
        end

        def template_data(payload)
          identifier = payload[:identifier]
          return nil if identifier.nil?

          data = { 'identifier' => relative_identifier(identifier.to_s) }
          data['layout'] = payload[:layout].to_s if payload[:layout]
          data
        end

        def relative_identifier(path)
          root = rails_root_path
          return path if root.nil? || root.empty?

          prefix = root.end_with?(File::SEPARATOR) ? root : "#{root}#{File::SEPARATOR}"
          path.start_with?(prefix) ? path[prefix.length..-1] : path
        end

        def rails_root_path
          if defined?(::Rails) && ::Rails.respond_to?(:root) && ::Rails.root
            ::Rails.root.to_s
          else
            Monitorio.project_root
          end
        end
      end
    end

    class ErrorSubscriber
      def report(error, handled:, severity:, context:, source: nil)
        return unless Monitorio.rails_error_subscriber
        return unless Monitorio.capture_exceptions && Monitorio.ingest_key_configured?

        error = Monitorio::Rails.reported_exception(error)
        return if error.nil? || Capture.captured?(error)
        return if source && source.to_s.end_with?('.active_support')
        return if Monitorio.excluded_exception?(error, check_rails_status: !handled)

        level = severity.nil? || severity.to_s.empty? ? 'error' : severity.to_s
        filtered_context = context.is_a?(Hash) ? Filtering.filter_context(context) : {}
        tags = source && !source.to_s.empty? ? { 'source' => source.to_s } : nil

        Capture._capture_exception(
          error,
          level: level,
          contexts: { 'rails.error' => filtered_context },
          tags: tags,
          mechanism: 'rails',
          handled: !!handled
        )
      rescue StandardError => e
        Monitorio.log_internal(:warn, "Monitorio could not report Rails.error exception: #{e}")
        nil
      end
    end
  end

  if defined?(::Rails::Railtie)
    class Railtie < ::Rails::Railtie
      initializer 'monitorio.configure_excluded_exceptions', before: :load_config_initializers do
        Monitorio.enable_rails_default_exclusions!
      end

      initializer 'monitorio.configure_project_root' do
        if defined?(::Rails) && ::Rails.respond_to?(:root) && ::Rails.root
          Monitorio.default_project_root = ::Rails.root.to_s
        end
      end

      initializer 'monitorio.use_rack_middleware' do |app|
        if defined?(::ActionDispatch::RequestId)
          app.config.middleware.insert_after ::ActionDispatch::RequestId, Monitorio::Rails::CaptureExceptions
        else
          app.config.middleware.unshift Monitorio::Rails::CaptureExceptions
        end

        if defined?(::ActionDispatch::DebugExceptions)
          app.config.middleware.insert_after ::ActionDispatch::DebugExceptions,
                                             Monitorio::Rails::RescuedExceptionInterceptor
        end
      end

      initializer 'monitorio.extend_active_job', before: :eager_load! do
        ::ActiveSupport.on_load(:active_job) do
          require 'monitorio/active_job'
          Monitorio::ActiveJob.install!(self)
        end
      end

      initializer 'monitorio.extend_action_controller', before: :eager_load! do
        ::ActiveSupport.on_load(:action_controller) do
          unless ancestors.include?(Monitorio::Rails::ControllerTransaction)
            include Monitorio::Rails::ControllerTransaction
          end
        end
      end

      config.after_initialize do
        Monitorio::Rails::Notifications.subscribe!
        Monitorio::Rails.register_error_subscriber! if Monitorio.rails_error_subscriber

        if defined?(::Sidekiq)
          require 'monitorio/sidekiq'
          Monitorio::Sidekiq.install!
        end

        require 'monitorio/rake' if defined?(::Rake::Application)
      end

      rake_tasks do
        require 'monitorio/rake'
      end
    end
  end
end
