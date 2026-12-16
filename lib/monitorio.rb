# frozen_string_literal: true

require 'logger'
require 'net/http'
require 'json'
require 'httparty'
require 'socket'
require 'time'
require 'yaml'

require 'monitorio/config'
require 'monitorio/error'
require 'monitorio/version'
require 'monitorio/user_agent'
require 'monitorio/scope'
require 'monitorio/local_variables'
require 'monitorio/filtering'
require 'monitorio/breadcrumbs'
require 'monitorio/hosts'
require 'monitorio/ingest'
require 'monitorio/capture'
require 'monitorio/monitor'
require 'monitorio/error_tracking'

module Monitorio
  JOB_SOURCE_FILE = __FILE__

  def self.default_config_path
    DEFAULT_CONFIG_FILES.find { |file| File.exist?(file) }
  end

  def self.read_config(path = nil)
    Monitorio.config = path || Monitorio.config || default_config_path
    unless Monitorio.config
      raise ConfigurationError.new(
        "Must include a path by setting Monitorio.config or passing a path to read_config e.g. \
        Monitorio.read_config('./monitorio.yaml')"
      )
    end

    conf = YAML.safe_load(File.read(Monitorio.config))
    conf.each do |k, _v|
      raise ConfigurationError.new("Invalid configuration variable: #{k}") unless Monitorio::YAML_KEYS.include?(k)
    end
    conf
  end

  def self.apply_config(rollback: false)
    conf = read_config
    # allow a significantly longer timeout on requests that are sending full yaml config. min 30 seconds.
    timeout = [Monitorio.timeout, 30].max
    monitors = Monitor.put(monitors: conf, format: Monitorio::Monitor::Formats::YAML, rollback: rollback,
                           timeout: timeout)
    count = 0
    # step through the different monitor types and count up all the returned configurations
    Monitorio::YAML_KEYS.each do |k|
      count += (monitors[k]&.count || 0)
    end
    puts("#{count} monitors #{rollback ? 'validated' : 'synced to Monitorio'}.")
  rescue ValidationError => e
    Monitorio.log_internal(:error, e)
  end

  def self.validate_config
    apply_config(rollback: true)
  end

  def self.generate_config(path = nil)
    config_path = path || Monitorio.config || DEFAULT_CONFIG_FILES.first
    yaml_content = Monitor.as_yaml

    File.open(config_path, 'w') do |file|
      file.write(yaml_content)
    end

    puts("Configuration saved to #{config_path}")
  end

  def self.scope
    Scope.current
  rescue StandardError => e
    Monitorio.log_internal(:warn, "Monitorio could not access the current scope: #{e}")
    nil
  end

  def self.with_scope(&block)
    Scope.with_scope(&block)
  end

  def self.set_user(user)
    Scope.current.set_user(user)
  rescue StandardError => e
    Monitorio.log_internal(:warn, "Monitorio could not set user on scope: #{e}")
    nil
  end

  def self.set_tag(key, value)
    Scope.current.set_tag(key, value)
  rescue StandardError => e
    Monitorio.log_internal(:warn, "Monitorio could not set tag on scope: #{e}")
    nil
  end

  def self.set_tags(tags)
    Scope.current.set_tags(tags)
  rescue StandardError => e
    Monitorio.log_internal(:warn, "Monitorio could not set tags on scope: #{e}")
    nil
  end

  def self.set_context(name, context)
    Scope.current.set_context(name, context)
  rescue StandardError => e
    Monitorio.log_internal(:warn, "Monitorio could not set context on scope: #{e}")
    nil
  end

  def self.set_extra(key, value)
    Scope.current.set_extra(key, value)
  rescue StandardError => e
    Monitorio.log_internal(:warn, "Monitorio could not set extra on scope: #{e}")
    nil
  end

  def self.set_extras(extras)
    Scope.current.set_extras(extras)
  rescue StandardError => e
    Monitorio.log_internal(:warn, "Monitorio could not set extras on scope: #{e}")
    nil
  end

  def self.add_breadcrumb(message = nil, category: nil, level: nil, type: nil, data: nil, timestamp: nil)
    Scope.current.add_breadcrumb(
      message,
      category: category,
      level: level,
      type: type,
      data: data,
      timestamp: timestamp
    )
  rescue StandardError => e
    Monitorio.log_internal(:warn, "Monitorio could not add breadcrumb: #{e}")
    nil
  end

  def self.clear_breadcrumbs
    Scope.current.clear_breadcrumbs
  rescue StandardError => e
    Monitorio.log_internal(:warn, "Monitorio could not clear breadcrumbs: #{e}")
    nil
  end

  def self.capture_exception(exception = nil, monitor: nil, series: nil, level: 'error',
                             tags: nil, extra: nil, fingerprint: nil, user: nil, contexts: nil)
    Capture.capture_exception(
      exception,
      monitor: monitor,
      series: series,
      level: level,
      tags: tags,
      extra: extra,
      fingerprint: fingerprint,
      user: user,
      contexts: contexts
    )
  end

  def self.capture_message(message, level: 'info', monitor: nil, series: nil,
                           tags: nil, extra: nil, fingerprint: nil, user: nil, contexts: nil)
    Capture.capture_message(
      message,
      level: level,
      monitor: monitor,
      series: series,
      tags: tags,
      extra: extra,
      fingerprint: fingerprint,
      user: user,
      contexts: contexts
    )
  end

  def self.flush(timeout: 2.0)
    Ingest.flush(timeout: timeout)
  end

  def self.safe_ping(monitor, params)
    monitor.ping(params)
  rescue StandardError => e
    Monitorio.log_internal(:warn, "Monitorio could not send the #{params[:state]} ping for #{monitor.key}: #{e}")
    false
  end

  def self.capture_job_exception(exception, key, series, env, capture_exceptions, mechanism: nil)
    should_capture = capture_exceptions.nil? ? Monitorio.capture_exceptions : capture_exceptions
    unless should_capture
      Capture.mark_opted_out(exception)
      return nil
    end
    return if Capture.captured?(exception)
    return if Monitorio.ingest_key.to_s.strip.empty?

    resolved_mechanism = mechanism
    if resolved_mechanism.nil?
      resolved_mechanism =
        if defined?(Monitorio::Sidekiq) && Monitorio::Sidekiq.active_in_current_thread?
          'sidekiq'
        else
          'monitorio.job'
        end
    end

    Capture._capture_exception(exception, monitor: key, series: series, env: env,
                                          mechanism: resolved_mechanism, handled: false)
  rescue StandardError => e
    Monitorio.log_internal(:warn, "Monitorio could not capture the exception raised in #{key}: #{e}")
    nil
  end

  def self.job(key, capture_exceptions: nil, mechanism: nil, &block)
    monitor = Monitor.new(key)
    series = Time.now.to_f
    safe_ping(monitor, state: 'run', series: series)
    token = Capture.bind_job(key, series, monitor.env)
    # The job runs in its own scope. What it puts on the scope is on its own events only.
    scope_entry = Monitorio.ingest_key_configured? ? Scope.push_scope : nil

    begin
      result = block.call
      safe_ping(monitor, state: 'complete', series: series)
      result
    rescue StandardError => e
      safe_ping(monitor, state: 'fail', message: Filtering.scrub_ping_message(e.message, 1600), series: series)
      capture_job_exception(e, key, series, monitor.env, capture_exceptions, mechanism: mechanism)
      raise e
    ensure
      Scope.pop_scope(scope_entry)
      Capture.unbind_job(token)
    end
  end

  module Sidekiq
    ACTIVE_KEY = :__monitorio_sidekiq_active

    @auto_enable = true if @auto_enable.nil?
    @auto_installed = false if @auto_installed.nil?
    @auto_installed_entry = nil if @auto_installed_entry.nil?
    @configure_server_registered = false if @configure_server_registered.nil?

    class << self
      def auto_enable
        @auto_enable
      end

      def auto_enable=(value)
        @auto_enable = !!value
        if @auto_enable
          if defined?(::Sidekiq)
            require 'monitorio/sidekiq' unless defined?(ServerMiddleware)
            install!
          end
        elsif defined?(ServerMiddleware)
          uninstall!
        end
      end

      def active_in_current_thread?
        Thread.current[ACTIVE_KEY] == true
      end

      def middleware_registered?
        false
      end
    end
  end
end

# Register exit flush first so the uncaught-exception hook runs before it (at_exit is LIFO).
Monitorio::Ingest.register_atexit
Monitorio::Capture.register_atexit

Monitorio.read_config(Monitorio.config) unless Monitorio.config.nil?

require 'monitorio/rack' if defined?(::Rack)
require 'monitorio/rails' if defined?(::Rails::Railtie)
require 'monitorio/sidekiq' if defined?(::Sidekiq)
require 'monitorio/rake' if defined?(::Rake::Application)
