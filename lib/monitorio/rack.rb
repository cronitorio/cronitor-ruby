# frozen_string_literal: true

require 'json'
require 'uri'
require 'monitorio'

module Monitorio
  module Rack
    MAX_BODY_BYTES = 10 * 1024
    CONTENT_HEADERS = %w[CONTENT_TYPE CONTENT_LENGTH].freeze
    IP_HEADERS = %w[
      X-Forwarded-For
      X-Real-Ip
      Real-Ip
      Client-Ip
      X-Client-Ip
      X-Cluster-Client-Ip
      True-Client-Ip
      Cf-Connecting-Ip
      Fastly-Client-Ip
      X-Original-Forwarded-For
      X-Envoy-External-Address
      X-Forwarded
      Forwarded
      Forwarded-For
      X-Originating-Ip
      X-Remote-Ip
      X-Remote-Addr
    ].freeze
    URL_HEADERS = %w[
      Referer
      Origin
      Location
    ].freeze
    ALWAYS_FILTERED_HEADERS = %w[
      Cookie
      Authorization
      Set-Cookie
      Proxy-Authorization
    ].freeze
    SENSITIVE_COOKIE_NAME_RE = /(?:\A|[^a-z0-9])sid(?:\z|[^a-z0-9])|sessid/i.freeze
    LOWERCASE_RE = /[a-z]/.freeze

    class << self
      def build_request(env)
        return {} unless env.is_a?(Hash)

        req = {}
        url = build_url(env)
        req['url'] = url unless url.nil? || url.empty?

        method = env['REQUEST_METHOD']
        req['method'] = method.to_s unless method.nil? || method.to_s.empty?

        qs = Filtering.filter_query_string(env['QUERY_STRING'])
        req['query_string'] = qs unless qs.nil? || qs.empty?

        headers = build_headers(env)
        req['headers'] = headers unless headers.empty?

        if Monitorio.send_default_pii
          cookies = extract_cookies(env)
          req['cookies'] = cookies unless cookies.empty?
        end

        env_data = build_env(env)
        req['env'] = env_data unless env_data.empty?

        if Monitorio.send_default_pii
          body_data = read_body_data(env)
          req['data'] = body_data unless body_data.nil?
        end

        req
      rescue StandardError => e
        Monitorio.logger&.warn("Monitorio could not extract Rack request data: #{e}")
        {}
      end

      def extract_client_ip(env)
        return nil unless env.is_a?(Hash)

        forwarded = env['HTTP_X_FORWARDED_FOR']
        if forwarded && !forwarded.to_s.strip.empty?
          first_ip = forwarded.to_s.split(',').first.to_s.strip
          return first_ip unless first_ip.empty?
        end

        remote = env['REMOTE_ADDR']
        remote_str = remote.to_s.strip
        remote_str.empty? ? nil : remote_str
      rescue StandardError
        nil
      end

      def sinatra_route_pattern(env)
        route = env['sinatra.route']
        return nil if route.nil?

        str = route.to_s.strip
        return nil if str.empty?

        parts = str.split(/\s+/, 2)
        parts.length == 2 ? parts[1] : parts[0]
      rescue StandardError
        nil
      end

      private

      def build_url(env)
        scheme = extract_scheme(env)
        host = extract_host(env, scheme)
        path = extract_path(env)

        if host && !host.empty?
          "#{scheme}://#{host}#{path}"
        else
          path
        end
      end

      def extract_scheme(env)
        scheme = env['rack.url_scheme']
        return scheme.to_s unless scheme.nil? || scheme.to_s.empty?

        env['HTTPS'].to_s.casecmp('on').zero? ? 'https' : 'http'
      end

      def extract_host(env, scheme)
        http_host = env['HTTP_HOST']
        return http_host.to_s unless http_host.nil? || http_host.to_s.empty?

        server_name = env['SERVER_NAME']
        return nil if server_name.nil? || server_name.to_s.empty?

        port = env['SERVER_PORT'].to_s
        default_port = scheme == 'https' ? '443' : '80'
        if !port.empty? && port != default_port
          "#{server_name}:#{port}"
        else
          server_name.to_s
        end
      end

      def extract_path(env)
        script = env['SCRIPT_NAME'].to_s
        path_info = env['PATH_INFO'].to_s
        full = "#{script}#{path_info}".split('?', 2).first.to_s
        full.empty? ? '/' : full
      end

      def build_headers(env)
        headers = {}
        env.each do |raw_key, value|
          key = raw_key.to_s
          if key == 'action_dispatch.request_id'
            headers['X-Request-Id'] ||= safe_header_value(value)
            next
          end

          next if LOWERCASE_RE.match?(key)
          next unless key.start_with?('HTTP_') || CONTENT_HEADERS.include?(key)
          next if synthetic_http_version?(key, value, env['SERVER_PROTOCOL'])

          header_name = format_header_name(key)
          next if !Monitorio.send_default_pii && IP_HEADERS.include?(header_name)

          headers[header_name] = filter_header_value(header_name, value)
        rescue StandardError
          next
        end
        headers
      end

      def synthetic_http_version?(key, value, server_protocol)
        return false unless key == 'HTTP_VERSION' && !server_protocol.nil?
        return false if rack_3_or_above?

        value.to_s == server_protocol.to_s
      end

      def rack_3_or_above?
        defined?(::Rack) && ::Rack.respond_to?(:release) &&
          Gem::Version.new(::Rack.release) >= Gem::Version.new('3.0')
      rescue StandardError
        false
      end

      def format_header_name(key)
        stripped = key.start_with?('HTTP_') ? key[5..-1] : key
        stripped.split('_').map(&:capitalize).join('-')
      end

      def filter_header_value(header_name, value)
        return Filtering::FILTERED if ALWAYS_FILTERED_HEADERS.include?(header_name)
        return Filtering::FILTERED if Filtering.sensitive_key?(header_name)

        str = safe_header_value(value)
        if url_like_header?(header_name, str)
          str = Filtering.filter_url(str)
        end
        Filtering.sensitive_value?(str) ? Filtering::FILTERED : str
      end

      # A header value is filtered as a URL when it holds an absolute URL, or when it is a path with a
      # query (X-Original-Url, X-Rewrite-Url and X-Forwarded-Uri carry one). The check reads the
      # value, not a list of header names.
      def url_like_header?(header_name, value)
        return false if value.empty?
        return true if value.include?('://')
        return true if value.start_with?('/') && value.include?('?')

        URL_HEADERS.include?(header_name) && value.include?('?')
      end

      def sensitive_cookie_name?(name)
        Filtering.sensitive_key?(name) || SENSITIVE_COOKIE_NAME_RE.match?(name.to_s)
      end

      def filter_cookie_value(name, value)
        return Filtering::FILTERED if sensitive_cookie_name?(name)

        str = safe_header_value(value)
        Filtering.sensitive_value?(str) ? Filtering::FILTERED : str
      end

      def safe_header_value(value)
        value.to_s.encode('UTF-8', invalid: :replace, undef: :replace, replace: '?')
      rescue StandardError
        ''
      end

      def extract_cookies(env)
        if env['rack.request.cookie_hash'].is_a?(Hash)
          result = {}
          env['rack.request.cookie_hash'].each do |k, v|
            next if k.nil?

            name = k.to_s
            result[name] = filter_cookie_value(name, v)
          end
          return result
        end

        raw = env['HTTP_COOKIE']
        return {} if raw.nil? || raw.to_s.strip.empty?

        cookies = {}
        raw.to_s.split(/[;,]\s*/).each do |pair|
          name, val = pair.split('=', 2)
          next if name.nil? || name.strip.empty?

          clean_name = name.strip
          cookies[clean_name] ||= filter_cookie_value(clean_name, val)
        end
        cookies
      rescue StandardError
        {}
      end

      def build_env(env)
        result = {}
        result['SERVER_NAME'] = env['SERVER_NAME'].to_s unless env['SERVER_NAME'].nil?
        result['SERVER_PORT'] = env['SERVER_PORT'].to_s unless env['SERVER_PORT'].nil?
        if Monitorio.send_default_pii && !env['REMOTE_ADDR'].nil?
          result['REMOTE_ADDR'] = env['REMOTE_ADDR'].to_s
        end
        result
      end

      def read_body_data(env)
        media_type = extract_media_type(env['CONTENT_TYPE'])
        return nil unless readable_media_type?(media_type)

        content_length = env['CONTENT_LENGTH']
        return nil if content_length && !content_length.to_s.empty? && content_length.to_i > MAX_BODY_BYTES

        body = env['rack.input']
        return nil unless body && body.respond_to?(:read) && body.respond_to?(:rewind)
        return nil if body.respond_to?(:size) && body.size.is_a?(Integer) && body.size > MAX_BODY_BYTES

        raw = read_and_rewind(body)
        return nil if raw.nil? || raw.empty? || raw.bytesize > MAX_BODY_BYTES

        parse_and_filter_body(raw, media_type)
      rescue StandardError
        nil
      end

      def extract_media_type(content_type)
        return nil if content_type.nil?

        content_type.to_s.split(';', 2).first.to_s.strip.downcase
      end

      def readable_media_type?(media_type)
        return false if media_type.nil? || media_type.empty?

        media_type == 'application/x-www-form-urlencoded' ||
          media_type == 'application/json' ||
          media_type.end_with?('+json')
      end

      def read_and_rewind(body)
        body.rewind
        body.read(MAX_BODY_BYTES + 1)
      ensure
        begin
          body.rewind
        rescue StandardError
          nil
        end
      end

      def parse_and_filter_body(raw, media_type)
        encoded = raw.encode('UTF-8', invalid: :replace, undef: :replace, replace: '?')
        if media_type == 'application/x-www-form-urlencoded'
          parsed = Filtering.parse_query(encoded)
          parsed.is_a?(Hash) && !parsed.empty? ? Filtering.filter_hash(parsed) : nil
        else
          parsed = JSON.parse(encoded)
          Filtering.filter_value(parsed)
        end
      rescue JSON::ParserError, StandardError
        nil
      end
    end

    class CaptureExceptions
      def initialize(app)
        @app = app
      end

      def call(env)
        return @app.call(env) unless Monitorio.ingest_key_configured?

        Monitorio.with_scope do |scope|
          initial_txn = prepare_scope(scope, env)

          begin
            response = @app.call(env)
          rescue Exception => e # rubocop:disable Lint/RescueException
            raise if e.is_a?(SystemExit) || e.is_a?(SignalException)

            finalize_scope_for_capture(scope, env, initial_txn)
            capture_if_eligible(e)
            raise
          end

          exception = collect_exception(env, response)
          if exception.is_a?(Exception)
            finalize_scope_for_capture(scope, env, initial_txn)
            capture_if_eligible(exception)
          end

          response
        end
      end

      private

      def mechanism_type
        'rack'
      end

      def check_rails_status?
        false
      end

      def prepare_scope(scope, env)
        scope.clear_breadcrumbs
        scope.request = Monitorio::Rack.build_request(env)

        txn = initial_transaction(env)
        scope.transaction = txn unless txn.nil? || txn.empty?
        # The route is not known yet. An event that is captured while the application handles the
        # request asks for it then.
        scope.transaction_source = -> { resolved_transaction(env) }

        apply_client_ip(scope, env)
        txn
      rescue StandardError => e
        Monitorio.logger&.warn("Monitorio could not prepare Rack scope: #{e}")
        nil
      end

      def initial_transaction(env)
        return nil unless env.is_a?(Hash)

        script = env['SCRIPT_NAME'].to_s
        path = env['PATH_INFO'].to_s
        full = "#{script}#{path}".split('?', 2).first.to_s
        full.empty? ? nil : full
      end

      def resolved_transaction(env)
        Monitorio::Rack.sinatra_route_pattern(env)
      end

      def finalize_scope_for_capture(scope, env, initial_txn)
        resolved = resolved_transaction(env)
        if resolved && !resolved.empty? && (scope.transaction.nil? || scope.transaction == initial_txn)
          scope.transaction = resolved
        end

        apply_client_ip(scope, env)
      rescue StandardError => e
        Monitorio.logger&.warn("Monitorio could not finalize Rack scope: #{e}")
      end

      def apply_client_ip(scope, env)
        return unless Monitorio.send_default_pii

        current_user = scope.user
        return if current_user.key?('ip_address')

        ip = Monitorio::Rack.extract_client_ip(env)
        scope.set_user(current_user.merge('ip_address' => ip)) if ip
      rescue StandardError
        nil
      end

      def collect_exception(env, response)
        return nil unless env.is_a?(Hash)

        status = response.is_a?(Array) ? response[0].to_i : 0
        return nil unless status >= 500

        env['rack.exception'] || env['sinatra.error']
      end

      def capture_if_eligible(exception)
        return nil unless Monitorio.capture_exceptions && Monitorio.ingest_key_configured?
        return nil if Capture.captured?(exception)
        return nil if Monitorio.excluded_exception?(exception, check_rails_status: check_rails_status?)

        Capture._capture_exception(exception, mechanism: mechanism_type, handled: false)
      rescue StandardError => e
        Monitorio.logger&.warn("Monitorio could not capture Rack exception: #{e}")
        nil
      end
    end
  end
end
