# frozen_string_literal: true

require 'monitorio'

begin
  require 'rake' unless defined?(::Rake::Application)
rescue LoadError
  nil
end

module Monitorio
  module Rake
    CURRENT_TASK_KEY = :__monitorio_rake_task
    FAILED_TASKS_KEPT = 10
    TASK_ARGUMENTS_RE = /\[.*\z/m.freeze

    @failed_tasks = []
    @failed_tasks_mutex = Mutex.new

    module ApplicationPatch
      def display_error_message(ex)
        Monitorio::Rake.capture_exception(ex, self)
        super
      end
    end

    module TaskPatch
      def execute(args = nil)
        previous = Thread.current[CURRENT_TASK_KEY]
        Thread.current[CURRENT_TASK_KEY] = name.to_s
        super
      rescue Exception => e # rubocop:disable Lint/RescueException
        Monitorio::Rake.note_failed_task(e, name)
        raise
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
        Monitorio.log_internal(:warn, "Monitorio could not install Rake integration: #{e}")
      end

      # Remembers the task whose body raised the exception. When a task invokes another task, the
      # innermost task is recorded first and stays.
      def note_failed_task(exception, name)
        @failed_tasks_mutex.synchronize do
          next if @failed_tasks.any? { |error, _name| error.equal?(exception) }

          @failed_tasks << [exception, name.to_s]
          @failed_tasks.shift while @failed_tasks.length > FAILED_TASKS_KEPT
        end
        nil
      rescue StandardError
        nil
      end

      def capture_exception(exception, application = nil)
        return nil unless Monitorio.capture_exceptions && Monitorio.ingest_key_configured?
        return nil if exception.nil? || exception.is_a?(SystemExit) || exception.is_a?(SignalException)
        return nil if Capture.captured?(exception)
        return nil if Monitorio.excluded_exception?(exception)

        task_name = resolve_task_name(exception, application)
        event_id = Monitorio.with_scope do |scope|
          if task_name && !task_name.empty?
            scope.transaction = task_name
            scope.set_tag('rake_task', task_name)
          end
          Capture._capture_exception(exception, mechanism: 'rake', handled: false)
        end

        Monitorio.flush(timeout: Ingest::ATEXIT_FLUSH_TIMEOUT) if event_id
        event_id
      rescue StandardError => e
        Monitorio.log_internal(:warn, "Monitorio could not capture Rake exception: #{e}")
        nil
      end

      private

      # The name of the task that raised. Without such a task (for example an error in the Rakefile),
      # the names of the top-level tasks. Task arguments are never part of the name.
      def resolve_task_name(exception, application)
        failed = take_failed_task(exception)
        return failed if failed && !failed.empty?

        current = Thread.current[CURRENT_TASK_KEY]
        return current if current && !current.empty?

        tasks = if application && application.respond_to?(:top_level_tasks)
                  Array(application.top_level_tasks).map { |task| task.to_s.sub(TASK_ARGUMENTS_RE, '') }
                else
                  []
                end
        tasks = tasks.reject(&:empty?)
        tasks.empty? ? nil : tasks.join(' ')
      rescue StandardError
        nil
      end

      def take_failed_task(exception)
        @failed_tasks_mutex.synchronize do
          index = @failed_tasks.index { |error, _name| error.equal?(exception) }
          index ? @failed_tasks.delete_at(index)[1] : nil
        end
      end
    end
  end
end

Monitorio::Rake.install!
