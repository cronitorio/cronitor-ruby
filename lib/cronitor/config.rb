# frozen_string_literal: true

module Cronitor
  MONITOR_TYPES = [
    TYPE_JOB = 'job',
    TYPE_HEARTBEAT = 'heartbeat',
    TYPE_CHECK = 'check',
    TYPE_ERROR = 'error'
  ].freeze
  YAML_KEYS = MONITOR_TYPES.map { |t| "#{t}s" }.freeze
  DEFAULT_INGEST_URL = 'https://cronitor.link'
  DEFAULT_TIMEOUT = 10
  DEFAULT_INGEST_TIMEOUT = 5
  DEFAULT_MAX_BREADCRUMBS = 100
  DEFAULT_BREADCRUMBS_LOGGER = %i[logger http].freeze
  INTERNAL_LOG_GUARD_KEY = :__cronitor_internal_logging
  REMOVED_ENV_VARS = {
    'CRONITOR_TELEMETRY_DOMAIN' =>
      'Set Cronitor.ingest_url or CRONITOR_INGEST_URL to the host for pings and error events ' \
      '(EU: https://eu.cronitor.link).',
    'CRONITOR_PING_TIMEOUT' =>
      'Set Cronitor.ingest_timeout or CRONITOR_INGEST_TIMEOUT to the seconds allowed for a ping or an error event.'
  }.freeze

  class << self
    attr_accessor :api_key, :api_version, :environment, :logger, :config,
                  :auto_discover_sidekiq, :ingest_url, :release, :capture_exceptions
    attr_reader :ingest_key, :include_local_variables, :project_root, :breadcrumbs_logger, :before_send
    attr_writer :timeout, :ingest_timeout, :max_breadcrumbs

    def configure(&block)
      block.call(self)
    end

    # A callable that gets every finished event and a hint, and returns the event to send or nil to
    # drop it. See the README section "Changing or dropping events".
    def before_send=(hook)
      unless hook.nil? || hook.respond_to?(:call)
        raise ArgumentError.new('Cronitor.before_send must respond to call(event, hint), or be nil')
      end

      @before_send = hook
    end

    # Seconds allowed for a call to the Cronitor REST API.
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
      LocalVariables.sync! if defined?(Cronitor::LocalVariables)
    end

    def ingest_key_configured?
      @ingest_key_configured == true
    end

    def include_local_variables=(value)
      @include_local_variables = !!value
      LocalVariables.sync! if defined?(Cronitor::LocalVariables)
    end

    def project_root=(value)
      @project_root = if value.nil?
                        nil
                      else
                        str = value.to_s
                        str == File::SEPARATOR ? str : str.sub(%r{#{Regexp.escape(File::SEPARATOR)}+\z}, '')
                      end
      Capture.reset_release_cache! if defined?(Cronitor::Capture)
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

    def positive_seconds(value, default)
      seconds = value.is_a?(Integer) ? value : Float(value)
      seconds.positive? && seconds.finite? ? seconds : default
    rescue StandardError
      default
    end
  end

  self.api_key = ENV.fetch('CRONITOR_API_KEY', nil)
  self.api_version = ENV.fetch('CRONITOR_API_VERSION', nil)
  self.environment = ENV.fetch('CRONITOR_ENVIRONMENT', nil)
  self.timeout = ENV.fetch('CRONITOR_TIMEOUT', DEFAULT_TIMEOUT)
  self.ingest_timeout = ENV.fetch('CRONITOR_INGEST_TIMEOUT', DEFAULT_INGEST_TIMEOUT)
  self.config = ENV.fetch('CRONITOR_CONFIG', nil)
  self.auto_discover_sidekiq = ENV.fetch('CRONITOR_AUTO_DISCOVER_SIDEKIQ', 'true').casecmp('true').zero? # https://github.com/cronitorio/cronitor-sidekiq
  self.ingest_key = ENV.fetch('CRONITOR_INGEST_KEY', nil)
  self.ingest_url = ENV.fetch('CRONITOR_INGEST_URL', DEFAULT_INGEST_URL)
  self.release = ENV.fetch('CRONITOR_RELEASE', nil)
  self.capture_exceptions = true
  self.project_root = Dir.pwd
  self.breadcrumbs_logger = DEFAULT_BREADCRUMBS_LOGGER.dup
  self.max_breadcrumbs = DEFAULT_MAX_BREADCRUMBS
  self.include_local_variables = false
  self.logger = Logger.new($stdout)
  logger.level = Logger::INFO

  REMOVED_ENV_VARS.each do |name, advice|
    next if ENV[name].to_s.strip.empty?

    log_internal(:warn, "#{name} is no longer supported and is ignored. #{advice}")
  end
end
