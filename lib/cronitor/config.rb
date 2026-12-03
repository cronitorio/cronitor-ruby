# frozen_string_literal: true

module Cronitor
  MONITOR_TYPES = [
    TYPE_JOB = 'job',
    TYPE_HEARTBEAT = 'heartbeat',
    TYPE_CHECK = 'check',
    TYPE_ERROR = 'error'
  ].freeze
  YAML_KEYS = MONITOR_TYPES.map { |t| "#{t}s" }.freeze

  class << self
    attr_accessor :api_key, :api_version, :environment, :logger, :config, :timeout, :ping_timeout,
                  :auto_discover_sidekiq, :telemetry_domain, :dsn, :ingest_key, :ingest_url, :release, :capture_exceptions

    def configure(&block)
      block.call(self)
    end
  end

  self.api_key = ENV.fetch('CRONITOR_API_KEY', nil)
  self.api_version = ENV.fetch('CRONITOR_API_VERSION', nil)
  self.environment = ENV.fetch('CRONITOR_ENVIRONMENT', nil)
  self.timeout = ENV.fetch('CRONITOR_TIMEOUT', 10)
  self.ping_timeout = ENV.fetch('CRONITOR_PING_TIMEOUT', 5)
  self.config = ENV.fetch('CRONITOR_CONFIG', nil)
  self.auto_discover_sidekiq = ENV.fetch('CRONITOR_AUTO_DISCOVER_SIDEKIQ', 'true').casecmp('true').zero? # https://github.com/cronitorio/cronitor-sidekiq
  self.telemetry_domain = ENV.fetch('CRONITOR_TELEMETRY_DOMAIN', 'cronitor.link')
  self.dsn = ENV.fetch('CRONITOR_DSN', nil)
  self.ingest_key = ENV.fetch('CRONITOR_INGEST_KEY', nil)
  self.ingest_url = ENV.fetch('CRONITOR_INGEST_URL', nil)
  self.release = ENV.fetch('CRONITOR_RELEASE', nil)
  self.capture_exceptions = true
  self.logger = Logger.new($stdout)
  logger.level = Logger::INFO
end
