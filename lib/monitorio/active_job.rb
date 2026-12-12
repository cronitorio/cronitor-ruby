# frozen_string_literal: true

require 'monitorio'

if defined?(::ActiveSupport) && !defined?(::ActiveSupport::Concern)
  begin
    require 'active_support/concern'
  rescue LoadError
    nil
  end
end

module Monitorio
  module ActiveJob
    MAX_ARGUMENTS = 20
    MAX_ARGUMENT_LENGTH = 512
    SIDEKIQ_ADAPTER_NAME = 'ActiveJob::QueueAdapters::SidekiqAdapter'
    ACTIVE_JOB_SCOPE_KEY = :__monitorio_active_job_scope

    if defined?(::ActiveSupport::Concern)
      extend ::ActiveSupport::Concern

      included do
        around_perform :monitorio_instrumentation if respond_to?(:around_perform)
      end
    else
      def self.included(base)
        if base.respond_to?(:around_perform)
          base.around_perform :monitorio_instrumentation
          base.extend(ClassMethods)
        elsif !base.is_a?(Class)
          base.singleton_class.prepend(Module.new do
            def included(target)
              super
              Monitorio::ActiveJob.included(target)
            end
          end)
        else
          base.extend(ClassMethods)
        end
      end
    end

    def self.install!(base = nil)
      target = base || (defined?(::ActiveJob::Base) ? ::ActiveJob::Base : nil)
      return unless target

      target.prepend(Instrumentation) unless target.ancestors.include?(Instrumentation)
      # ActiveJob fills in the arguments and counts the execution after perform_now starts. This
      # callback runs before the other perform callbacks and writes the job context again, so that an
      # event sent from a callback describes the job that runs.
      if target.respond_to?(:set_callback) && !target.ancestors.include?(ContextRefresh)
        target.include(ContextRefresh)
        target.set_callback(:perform, :around, :monitorio_refresh_active_job_context, prepend: true)
      end
    rescue StandardError => e
      Monitorio.log_internal(:warn, "Monitorio could not install ActiveJob integration: #{e}")
    end

    def self.skip_capture_for_sidekiq?(job)
      return false unless defined?(Monitorio::Sidekiq)
      return true if Monitorio::Sidekiq.active_in_current_thread?

      sidekiq_adapter?(job) && Monitorio::Sidekiq.middleware_registered?
    rescue StandardError
      false
    end

    def self.sidekiq_adapter?(job)
      return false unless job.class.respond_to?(:queue_adapter)

      adapter = job.class.queue_adapter
      adapter.class.name == SIDEKIQ_ADAPTER_NAME
    rescue StandardError
      false
    end

    def self.capture_mechanism
      if defined?(Monitorio::Sidekiq) && Monitorio::Sidekiq.active_in_current_thread?
        'sidekiq'
      else
        'active_job'
      end
    end

    def self.apply_job_scope(scope, job)
      scope.set_context('active_job', build_context(job))
      tags = build_tags(job)
      scope.set_tags(tags) unless tags.empty?
    rescue StandardError => e
      Monitorio.log_internal(:warn, "Monitorio could not prepare ActiveJob scope: #{e}")
    end

    def self.build_context(job)
      ctx = {
        'job_class' => job.class.name,
        'job_id' => safe_attr(job, :job_id),
        'provider_job_id' => safe_attr(job, :provider_job_id),
        'queue_name' => safe_attr(job, :queue_name),
        'executions' => safe_attr(job, :executions),
        'enqueued_at' => safe_attr(job, :enqueued_at)
      }
      arguments = safe_attr(job, :arguments)
      if Monitorio.send_default_pii
        ctx['arguments'] = format_arguments(arguments)
      else
        ctx['argument_types'] = Filtering.argument_types(arguments, max_items: MAX_ARGUMENTS)
      end
      ctx.compact
    rescue StandardError
      {}
    end

    def self.build_tags(job)
      tags = {}
      job_id = safe_attr(job, :job_id)
      queue = safe_attr(job, :queue_name)
      provider_job_id = safe_attr(job, :provider_job_id)

      tags['job_id'] = job_id unless job_id.nil? || job_id.to_s.empty?
      tags['queue'] = queue unless queue.nil? || queue.to_s.empty?
      tags['provider_job_id'] = provider_job_id unless provider_job_id.nil? || provider_job_id.to_s.empty?
      tags
    rescue StandardError
      {}
    end

    def self.format_arguments(args)
      return [] unless args.is_a?(Array)

      param_filter = Filtering.rails_parameter_filter
      args.first(MAX_ARGUMENTS).map do |arg|
        filtered = Filtering.filter_value(arg, use_rails_filter: true, param_filter: param_filter)
        inspected = Filtering.safe_inspect(filtered)
        inspected = Filtering::FILTERED if Filtering.sensitive_value?(inspected)
        Filtering.truncate(inspected, MAX_ARGUMENT_LENGTH)
      end
    rescue StandardError
      []
    end

    def self.safe_attr(obj, name)
      obj.respond_to?(name) ? obj.public_send(name) : nil
    rescue StandardError
      nil
    end
    private_class_method :safe_attr

    module ClassMethods
      def monitorio_disabled(disabled)
        @monitorio_disabled = !!disabled
      end
      alias cronitor_disabled monitorio_disabled

      def monitorio_disabled?
        @monitorio_disabled || false
      end
      alias cronitor_disabled? monitorio_disabled?

      def monitorio_key(key)
        @monitorio_key = key
      end
      alias cronitor_key monitorio_key

      def monitorio_job_key
        @monitorio_key || name
      end
      alias cronitor_job_key monitorio_job_key
    end

    module ContextRefresh
      private

      def monitorio_refresh_active_job_context
        Monitorio::ActiveJob.apply_job_scope(Scope.current, self) if Thread.current[ACTIVE_JOB_SCOPE_KEY]
        yield
      end
    end

    module Instrumentation
      def perform_now
        return super unless Monitorio.ingest_key_configured?
        return super if Monitorio::ActiveJob.skip_capture_for_sidekiq?(self)

        Monitorio.with_scope do |scope|
          previous = Thread.current[ACTIVE_JOB_SCOPE_KEY]
          Thread.current[ACTIVE_JOB_SCOPE_KEY] = true
          begin
            begin
              scope.clear_breadcrumbs
              scope.transaction = self.class.name unless self.class.name.nil?
              Monitorio::ActiveJob.apply_job_scope(scope, self)
            rescue StandardError => e
              Monitorio.log_internal(:warn, "Monitorio could not prepare ActiveJob scope: #{e}")
            end

            begin
              super
            rescue Exception => e # rubocop:disable Lint/RescueException
              raise if e.is_a?(SystemExit) || e.is_a?(SignalException)

              Monitorio::ActiveJob.apply_job_scope(scope, self)
              Monitorio::ActiveJob.capture_job_error(e)
              raise
            end
          ensure
            Thread.current[ACTIVE_JOB_SCOPE_KEY] = previous
          end
        end
      end
    end

    def self.capture_job_error(exception)
      return nil unless Monitorio.capture_exceptions && Monitorio.ingest_key_configured?
      return nil if Capture.captured?(exception)
      return nil if Monitorio.excluded_exception?(exception)

      Capture._capture_exception(exception, mechanism: 'active_job', handled: false)
    rescue StandardError => e
      Monitorio.log_internal(:warn, "Monitorio could not capture ActiveJob exception: #{e}")
      nil
    end

    private

    def monitorio_instrumentation(&block)
      if should_ping?
        Monitorio.job(self.class.monitorio_job_key, mechanism: Monitorio::ActiveJob.capture_mechanism, &block)
      else
        yield
      end
    end

    def should_ping?
      !self.class.monitorio_disabled? && !Monitor.new(self.class.monitorio_job_key).ping_key.nil?
    end
  end
end
