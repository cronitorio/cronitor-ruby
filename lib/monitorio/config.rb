# frozen_string_literal: true

module Monitorio
  MONITOR_TYPES = [
    TYPE_JOB = 'job',
    TYPE_HEARTBEAT = 'heartbeat',
    TYPE_CHECK = 'check',
    TYPE_ERROR = 'error'
  ].freeze
  YAML_KEYS = MONITOR_TYPES.map { |t| "#{t}s" }.freeze
  DEFAULT_CONFIG_FILES = %w[./monitorio.yaml ./cronitor.yaml].freeze
  DEFAULT_INGEST_URL = 'https://ingest.monitor.io'
  DEFAULT_TIMEOUT = 10
  DEFAULT_INGEST_TIMEOUT = 5
  DEFAULT_MAX_BREADCRUMBS = 100
  DEFAULT_BREADCRUMBS_LOGGER = %i[logger http].freeze
  INTERNAL_LOG_GUARD_KEY = :__monitorio_internal_logging
  SIDEKIQ_EXCLUDED_EXCEPTIONS = [
    'Sidekiq::JobRetry::Handled',
    'Sidekiq::JobRetry::Skip'
  ].freeze
  RAILS_DEFAULT_EXCLUDED_EXCEPTIONS = [
    'AbstractController::ActionNotFound',
    'ActionController::BadRequest',
    'ActionController::InvalidAuthenticityToken',
    'ActionController::InvalidCrossOriginRequest',
    'ActionController::MethodNotAllowed',
    'ActionController::NotImplemented',
    'ActionController::ParameterMissing',
    'ActionController::RoutingError',
    'ActionController::TooManyRequests',
    'ActionController::UnknownAction',
    'ActionController::UnknownFormat',
    'ActionController::UnknownHttpMethod',
    'ActionDispatch::Http::MimeNegotiation::InvalidType',
    'ActionDispatch::Http::Parameters::ParseError',
    # Any client can cause it with two headers, and its message holds the client addresses.
    'ActionDispatch::RemoteIp::IpSpoofAttackError',
    'ActiveRecord::RecordNotFound'
  ].freeze
  RAILS_WRAPPER_EXCEPTIONS = [
    'ActionView::Template::Error'
  ].freeze
  DEFAULT_EXCLUDED_EXCEPTIONS = SIDEKIQ_EXCLUDED_EXCEPTIONS.dup.freeze
  REMOVED_ENV_VARS = {
    'CRONITOR_TELEMETRY_DOMAIN' =>
      'Set Monitorio.ingest_url or MONITORIO_INGEST_URL to the host for pings and error events ' \
      '(EU: https://eu.ingest.monitor.io).',
    'CRONITOR_PING_TIMEOUT' =>
      'Set Monitorio.ingest_timeout or MONITORIO_INGEST_TIMEOUT to the seconds allowed for a ping or an error event.'
  }.freeze

  class << self
    attr_accessor :api_key, :api_version, :environment, :logger, :config,
                  :auto_discover_sidekiq, :ingest_url, :release, :capture_exceptions
    attr_reader :ingest_key, :include_local_variables, :project_root, :breadcrumbs_logger,
                :send_default_pii, :excluded_exceptions, :rails_error_subscriber, :before_send
    attr_writer :timeout, :ingest_timeout, :max_breadcrumbs

    def configure(&block)
      block.call(self)
    end

    # A callable that gets every finished event and a hint, and returns the event to send or nil to
    # drop it. See the README section "Changing or dropping events".
    def before_send=(hook)
      unless hook.nil? || hook.respond_to?(:call)
        raise ArgumentError.new('Monitorio.before_send must respond to call(event, hint), or be nil')
      end

      @before_send = hook
    end

    # Seconds allowed for a call to the Monitorio REST API.
    def timeout
      positive_seconds(@timeout, DEFAULT_TIMEOUT)
    end

    # Seconds allowed for a telemetry ping or an error envelope.
    def ingest_timeout
      positive_seconds(@ingest_timeout, DEFAULT_INGEST_TIMEOUT)
    end

    def ingest_key=(value)
      @ingest_key = value
      @ingest_key_configured = !value.nil? && !value.to_s.strip.empty?
      LocalVariables.sync! if defined?(Monitorio::LocalVariables)
    end

    def ingest_key_configured?
      @ingest_key_configured == true
    end

    def include_local_variables=(value)
      @include_local_variables = !!value
      LocalVariables.sync! if defined?(Monitorio::LocalVariables)
    end

    def project_root=(value)
      @project_root_explicit = true
      assign_project_root(value)
    end

    def project_root_explicit?
      @project_root_explicit == true
    end

    def default_project_root=(value)
      return if project_root_explicit?

      assign_project_root(value)
    end

    def send_default_pii=(value)
      @send_default_pii = !!value
    end

    def rails_error_subscriber=(value)
      @rails_error_subscriber = !!value
    end

    def excluded_exceptions=(value)
      @excluded_exceptions_explicit = true
      @excluded_exceptions = value.nil? ? [] : Array(value)
    end

    def enable_rails_default_exclusions!
      return if @rails_default_exclusions_enabled || @excluded_exceptions_explicit

      @rails_default_exclusions_enabled = true
      RAILS_DEFAULT_EXCLUDED_EXCEPTIONS.each do |name|
        @excluded_exceptions << name unless @excluded_exceptions.include?(name)
      end
    end

    def excluded_exception?(exception, check_rails_status: false)
      return false if exception.nil?

      configured = excluded_exceptions
      return false if configured.nil? || configured.empty?

      return true if exception_matches_list?(exception, configured)

      if check_rails_status && defined?(::ActionDispatch::ExceptionWrapper)
        unwrapped = unwrap_rails_wrapper_exception(exception)
        return true if !unwrapped.equal?(exception) && exception_matches_list?(unwrapped, configured)

        unless @rails_default_exclusions_enabled &&
               exception_matches_list?(unwrapped, RAILS_DEFAULT_EXCLUDED_EXCEPTIONS)
          status = rails_status_code_for(unwrapped)
          return true if status.is_a?(Integer) && status >= 400 && status < 500
        end
      end

      false
    rescue StandardError
      false
    end

    def breadcrumbs_logger=(value)
      @breadcrumbs_logger = if value.nil?
                              []
                            else
                              Array(value).map(&:to_sym)
                            end
    rescue StandardError
      @breadcrumbs_logger = []
    end

    def max_breadcrumbs
      return DEFAULT_MAX_BREADCRUMBS if @max_breadcrumbs.nil?

      val = Integer(@max_breadcrumbs)
      val >= 0 ? val : 0
    rescue StandardError
      DEFAULT_MAX_BREADCRUMBS
    end

    # The exception that Rails wrapper exceptions wrap, or the exception itself. Rails raises
    # ActionView::Template::Error for an error in a view and reports the wrapped exception.
    def unwrap_rails_wrapper_exception(exception)
      wrappers = if defined?(::ActionDispatch::ExceptionWrapper) &&
                    ::ActionDispatch::ExceptionWrapper.respond_to?(:wrapper_exceptions)
                   Array(::ActionDispatch::ExceptionWrapper.wrapper_exceptions)
                 else
                   RAILS_WRAPPER_EXCEPTIONS
                 end

      current = exception
      seen = {}.compare_by_identity
      while current.is_a?(Exception) && !seen[current] &&
            exception_matches_list?(current, wrappers) &&
            current.respond_to?(:cause) && current.cause.is_a?(Exception)
        seen[current] = true
        current = current.cause
      end
      current
    end

    def log_internal(level, message)
      target = logger
      return nil if target.nil?

      previous = Thread.current[INTERNAL_LOG_GUARD_KEY]
      Thread.current[INTERNAL_LOG_GUARD_KEY] = true
      target.public_send(level, message)
    rescue StandardError
      nil
    ensure
      Thread.current[INTERNAL_LOG_GUARD_KEY] = previous
    end

    private

    def assign_project_root(value)
      @project_root = if value.nil?
                        nil
                      else
                        str = value.to_s
                        str == File::SEPARATOR ? str : str.sub(%r{#{Regexp.escape(File::SEPARATOR)}+\z}, '')
                      end
      Capture.reset_release_cache! if defined?(Monitorio::Capture)
    end

    def exception_matches_list?(exception, list)
      ancestor_names = nil
      list.any? do |entry|
        if entry.is_a?(Module)
          exception.is_a?(entry)
        else
          target = entry.to_s
          ancestor_names ||= exception.class.ancestors.map(&:name).compact
          ancestor_names.include?(target)
        end
      end
    end

    def rails_status_code_for(exception)
      name = exception.class.name
      return nil if name.nil?

      ::ActionDispatch::ExceptionWrapper.status_code_for_exception(name)
    rescue StandardError
      nil
    end

    def env_fetch(primary, fallback, default = nil)
      val = ENV.fetch(primary, nil)
      return val unless val.nil? || val.empty?

      val = ENV.fetch(fallback, nil)
      return val unless val.nil? || val.empty?

      default
    end

    def positive_seconds(value, default)
      seconds = value.is_a?(Integer) ? value : Float(value)
      seconds.positive? && seconds.finite? ? seconds : default
    rescue StandardError
      default
    end
  end

  self.api_key = env_fetch('MONITORIO_API_KEY', 'CRONITOR_API_KEY')
  self.api_version = env_fetch('MONITORIO_API_VERSION', 'CRONITOR_API_VERSION')
  self.environment = env_fetch('MONITORIO_ENVIRONMENT', 'CRONITOR_ENVIRONMENT')
  self.timeout = env_fetch('MONITORIO_TIMEOUT', 'CRONITOR_TIMEOUT', DEFAULT_TIMEOUT)
  self.ingest_timeout = env_fetch('MONITORIO_INGEST_TIMEOUT', 'CRONITOR_INGEST_TIMEOUT', DEFAULT_INGEST_TIMEOUT)
  self.config = env_fetch('MONITORIO_CONFIG', 'CRONITOR_CONFIG')
  self.auto_discover_sidekiq = env_fetch(
    'MONITORIO_AUTO_DISCOVER_SIDEKIQ', 'CRONITOR_AUTO_DISCOVER_SIDEKIQ', 'true'
  ).casecmp('true').zero?
  self.ingest_key = env_fetch('MONITORIO_INGEST_KEY', 'CRONITOR_INGEST_KEY')
  self.ingest_url = env_fetch('MONITORIO_INGEST_URL', 'CRONITOR_INGEST_URL', DEFAULT_INGEST_URL)
  self.release = env_fetch('MONITORIO_RELEASE', 'CRONITOR_RELEASE')
  self.capture_exceptions = true
  self.default_project_root = Dir.pwd
  self.breadcrumbs_logger = DEFAULT_BREADCRUMBS_LOGGER.dup
  self.max_breadcrumbs = DEFAULT_MAX_BREADCRUMBS
  self.include_local_variables = false
  self.send_default_pii = false
  @excluded_exceptions = DEFAULT_EXCLUDED_EXCEPTIONS.dup
  @excluded_exceptions_explicit = false
  @rails_default_exclusions_enabled = false
  self.rails_error_subscriber = true
  self.logger = Logger.new($stdout)
  logger.level = Logger::INFO

  REMOVED_ENV_VARS.each do |name, advice|
    next if ENV[name].to_s.strip.empty?

    log_internal(:warn, "#{name} is no longer supported and is ignored. #{advice}")
  end
end
