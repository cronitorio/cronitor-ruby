# frozen_string_literal: true

require 'logger'
require 'net/http'
require 'uri'

module Monitorio
  module Breadcrumbs
    LOGGER_GUARD_KEY = :__monitorio_logger_breadcrumb_guard
    HTTP_ACTIVE_KEY = :__monitorio_http_breadcrumb_active

    SEVERITY_LEVELS = {
      ::Logger::DEBUG => 'debug',
      ::Logger::INFO => 'info',
      ::Logger::WARN => 'warning',
      ::Logger::ERROR => 'error',
      ::Logger::FATAL => 'fatal'
    }.freeze

    MONITORIO_DOMAINS = %w[cronitor.io cronitor.link monitor.io].freeze

    # The scrubber reads this many bytes past the breadcrumb message limit. It then also removes a
    # secret that starts before the limit and ends after it.
    SCRUB_MARGIN_BYTES = 1024

    module LoggerPatch
      def add(severity, message = nil, progname = nil, &block)
        return super unless Monitorio.ingest_key_configured?
        return super if equal?(Monitorio.logger)
        return super unless Monitorio.breadcrumbs_logger.include?(:logger)
        return super if Thread.current[LOGGER_GUARD_KEY] || Thread.current[Monitorio::INTERNAL_LOG_GUARD_KEY]

        sev = severity || ::Logger::UNKNOWN
        current_level = safe_logger_level
        return super if current_level.is_a?(Integer) && sev < current_level

        if message.nil? && block
          return super if @logdev.nil?

          evaluated = block.call
          result = evaluated.nil? ? super(severity, nil, progname) { nil } : super(severity, evaluated, progname)
          record_logger_breadcrumb(sev, evaluated, progname.nil? ? @progname : progname)
        elsif message.nil?
          result = super
          record_logger_breadcrumb(sev, progname.nil? ? @progname : progname, @progname)
        else
          result = super
          record_logger_breadcrumb(sev, message, progname.nil? ? @progname : progname)
        end

        result
      end

      private

      def safe_logger_level
        level
      rescue StandardError
        nil
      end

      def record_logger_breadcrumb(severity, message, progname)
        Thread.current[LOGGER_GUARD_KEY] = true
        text = format_breadcrumb_message(message)
        return if text.empty?

        text = bounded_breadcrumb_text(text)
        text = Monitorio::Filtering.scrub_log_message(text)

        category = progname.nil? || progname.to_s.empty? ? 'logger' : progname.to_s
        Monitorio::Scope.current.add_breadcrumb(
          text,
          category: category,
          level: SEVERITY_LEVELS[severity]
        )
      rescue StandardError
        nil
      ensure
        Thread.current[LOGGER_GUARD_KEY] = false
      end

      # Cuts the message before the scrubber reads it, so the cost of one Logger call does not grow with
      # the size of the line. The scope cuts the breadcrumb to its limit later.
      def bounded_breadcrumb_text(text)
        max_bytes = Monitorio::Scope::MAX_BREADCRUMB_MESSAGE_BYTES + SCRUB_MARGIN_BYTES
        return text if text.bytesize <= max_bytes

        cut = text.byteslice(0, max_bytes)
        cut.valid_encoding? || !text.valid_encoding? ? cut : cut.scrub('')
      end

      def format_breadcrumb_message(message)
        return '' if message.nil?

        if message.is_a?(Exception)
          "#{message.message} (#{message.class})".strip
        else
          message.to_s.strip
        end
      rescue StandardError
        ''
      end
    end

    module NetHttpPatch
      def request(req, body = nil, &block)
        return super unless Monitorio.ingest_key_configured?
        return super unless Monitorio.breadcrumbs_logger.include?(:http)

        active = Thread.current[HTTP_ACTIVE_KEY]
        return super if active && active.include?(object_id)

        host = monitorio_extract_host(req)
        return super if monitorio_ignored_host?(host)

        active ||= (Thread.current[HTTP_ACTIVE_KEY] = [])
        active << object_id
        begin
          res = super
        ensure
          active.pop
        end

        monitorio_record_http_breadcrumb(req, res)
        res
      end

      private

      def monitorio_extract_host(req)
        uri = req.respond_to?(:uri) ? req.uri : nil
        (uri && uri.host) || address
      rescue StandardError
        address
      end

      def monitorio_ignored_host?(host)
        return false if host.nil?

        normalized = host.to_s.downcase.sub(/\A\[/, '').sub(/\]\z/, '')
        return true if MONITORIO_DOMAINS.any? { |d| normalized == d || normalized.end_with?(".#{d}") }

        ingest_host = monitorio_ingest_host
        !ingest_host.nil? && normalized == ingest_host
      rescue StandardError
        false
      end

      def monitorio_ingest_host
        base = Monitorio::Ingest.base_url
        return nil if base.nil?

        parsed = URI.parse(base)
        host = parsed.host
        host ? host.downcase.sub(/\A\[/, '').sub(/\]\z/, '') : nil
      rescue StandardError
        nil
      end

      def monitorio_record_http_breadcrumb(req, res)
        data = {
          'method' => req.method.to_s,
          'url' => monitorio_sanitized_url(req)
        }
        data['status_code'] = res.code.to_i if res.respond_to?(:code) && !res.code.nil?

        Monitorio::Scope.current.add_breadcrumb(
          nil,
          type: 'http',
          category: 'net.http',
          data: data
        )
      rescue StandardError
        nil
      end

      def monitorio_sanitized_url(req)
        uri = req.respond_to?(:uri) ? req.uri : nil
        if uri && uri.host
          scheme = uri.scheme || (use_ssl? ? 'https' : 'http')
          host = uri.host
          req_port = uri.port
          path = uri.path.to_s
        else
          scheme = use_ssl? ? 'https' : 'http'
          host = address.to_s
          req_port = port
          raw_path = req.respond_to?(:path) ? req.path.to_s : ''
          path = raw_path.split('?', 2).first.to_s.split('#', 2).first.to_s
        end

        host_part = host.include?(':') && !host.start_with?('[') ? "[#{host}]" : host
        default_port = scheme == 'https' ? 443 : 80
        port_part = req_port && req_port != default_port ? ":#{req_port}" : ''
        "#{scheme}://#{host_part}#{port_part}#{path}"
      end
    end

    def self.install!
      ::Logger.prepend(LoggerPatch) unless ::Logger.ancestors.include?(LoggerPatch)
      ::Net::HTTP.prepend(NetHttpPatch) unless ::Net::HTTP.ancestors.include?(NetHttpPatch)
    end
  end
end

Monitorio::Breadcrumbs.install!
