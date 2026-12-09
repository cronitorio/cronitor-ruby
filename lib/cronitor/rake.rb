# frozen_string_literal: true

require 'cronitor'

begin
  require 'rake' unless defined?(::Rake::Application)
rescue LoadError
  nil
end

module Cronitor
  module Rake
    CURRENT_TASK_KEY = :__cronitor_rake_task

    module ApplicationPatch
      def display_error_message(ex)
        Cronitor::Rake.capture_exception(ex, self)
        super
      end
    end

    module TaskPatch
      def execute(args = nil)
        previous = Thread.current[CURRENT_TASK_KEY]
        Thread.current[CURRENT_TASK_KEY] = name.to_s
        super
      ensure
        Thread.current[CURRENT_TASK_KEY] = previous
      end
    end

    class << self
      def install!
        return unless defined?(::Rake::Application)

        unless ::Rake::Application.ancestors.include?(ApplicationPatch)
          ::Rake::Application.prepend(ApplicationPatch)
        end
        if defined?(::Rake::Task) && !::Rake::Task.ancestors.include?(TaskPatch)
          ::Rake::Task.prepend(TaskPatch)
        end
      rescue StandardError => e
        Cronitor.log_internal(:warn, "Cronitor could not install Rake integration: #{e}")
      end

      def capture_exception(exception, application = nil)
        return nil unless Cronitor.capture_exceptions && Cronitor.ingest_key_configured?
        return nil if exception.nil? || exception.is_a?(SystemExit) || exception.is_a?(SignalException)
        return nil if Capture.captured?(exception)
        return nil if Cronitor.excluded_exception?(exception)

        task_name = resolve_task_name(application)
        event_id = Cronitor.with_scope do |scope|
          if task_name && !task_name.empty?
            scope.transaction = task_name
            scope.set_tag('rake_task', task_name)
          end
          Capture._capture_exception(exception, mechanism: 'rake', handled: false)
        end

        Cronitor.flush(timeout: Ingest::ATEXIT_FLUSH_TIMEOUT) if event_id
        event_id
      rescue StandardError => e
        Cronitor.log_internal(:warn, "Cronitor could not capture Rake exception: #{e}")
        nil
      end

      private

      def resolve_task_name(application)
        tasks = if application && application.respond_to?(:top_level_tasks)
                  Array(application.top_level_tasks).map(&:to_s).reject(&:empty?)
                else
                  []
                end
        return tasks.join(' ') unless tasks.empty?

        current = Thread.current[CURRENT_TASK_KEY]
        current && !current.empty? ? current : nil
      rescue StandardError
        nil
      end
    end
  end
end

Cronitor::Rake.install!
