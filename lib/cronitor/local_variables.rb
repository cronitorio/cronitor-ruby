# frozen_string_literal: true

module Cronitor
  module LocalVariables
    VARS_IVAR = :@__cronitor_local_vars
    TRACE_GUARD_KEY = :__cronitor_local_vars_guard
    MAX_VARS = 50
    MAX_VALUE_LENGTH = 256
    MAX_INSPECT_STRING_LENGTH = 4096
    FILTERED = '[Filtered]'
    FILTERED_SENTINEL = Object.new.freeze
    UNREADABLE_SENTINEL = Object.new.freeze

    SENSITIVE_SUBSTRING_RE =
      /(?:password|passwd|secret|token|api[_-]?key|credential|session|csrf|cookie|private[_-]?key|access[_-]?key|bearer|signature|authorization)/i.freeze
    SENSITIVE_SEGMENT_EDGE_RE =
      /(?:\A|[^a-z0-9])(?:auth|jwt|dsn|card|cvv|cvc|iban|ssn|pin)|(?:auth|jwt|dsn|card|cvv|cvc|iban|ssn|pin)(?:\z|[^a-z0-9])/i.freeze
    DIGIT_RUN_RE = /\d+(?:[ \-.]\d+)*/.freeze

    URI_USERINFO_RE = %r{([a-z][a-z0-9+.\-]*://)([^\s/@"'<>]+)@}i.freeze
    QUERY_PARAM_RE = /([?&])([A-Za-z0-9_.\-%]+)=([^&\s#"'>\]]*)/.freeze
    QUOTED_KEY_KV_RE =
      /(["'])([A-Za-z0-9_.\-]+)\1(\s*(?:=>|:)\s*)("(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|[^\s,})\]>&;#]+)/.freeze
    SYMBOL_ARROW_KV_RE =
      /(^|[\s{,(\[;<]):([A-Za-z_][A-Za-z0-9_]*)(\s*=>\s*)("(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|[^\s,})\]>&;#]+)/.freeze
    IDENT_KV_RE =
      /(^|[\s{,(\[;<"'])(@?)([A-Za-z_][A-Za-z0-9_]*)(\s*(?::(?![:\/])|=(?![=>]))\s*)("(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|[^\s,})\]>&;#"']+)/.freeze

    @mutex = Mutex.new
    @tracepoint = nil

    class << self
      def enabled?
        @mutex.synchronize { !@tracepoint.nil? && @tracepoint.enabled? }
      end

      def sync!
        should_enable = Cronitor.include_local_variables && Cronitor.ingest_key_configured?
        @mutex.synchronize do
          if should_enable
            @tracepoint ||= TracePoint.new(:raise) { |tp| handle_raise(tp) }
            @tracepoint.enable unless @tracepoint.enabled?
          elsif @tracepoint && @tracepoint.enabled?
            @tracepoint.disable
          end
        end
      rescue StandardError => e
        Cronitor.log_internal(:warn, "Cronitor could not toggle local variable capture: #{e}")
      end

      def for_exception(exc)
        return nil unless Cronitor.include_local_variables
        return nil unless exc.instance_variable_defined?(VARS_IVAR)

        raw = exc.instance_variable_get(VARS_IVAR)
        return nil unless raw.is_a?(Hash) && !raw.empty?

        formatted = {}
        raw.each do |key, value|
          formatted[key] = format_value(value)
        end
        formatted
      rescue Exception # rubocop:disable Lint/RescueException
        nil
      end

      def sensitive_name?(name)
        str = name.to_s
        return true if SENSITIVE_SUBSTRING_RE.match?(str)

        normalized = if /[A-Z]/.match?(str)
                       str.gsub(/([a-z\d])([A-Z])/, '\1_\2').gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2')
                     else
                       str
                     end
        SENSITIVE_SEGMENT_EDGE_RE.match?(normalized)
      end

      def contains_luhn_card?(text)
        return false unless text.is_a?(String)
        return false if text.count('0-9') < 13

        text.scan(DIGIT_RUN_RE).each do |run|
          groups = run.split(/[ \-.]/)
          count = groups.length
          i = 0
          while i < count
            digits = +''
            j = i
            while j < count
              digits << groups[j]
              len = digits.length
              break if len > 19
              return true if len >= 13 && luhn_valid?(digits)

              j += 1
            end
            i += 1
          end
        end

        false
      end

      def luhn_valid?(digits)
        return false unless digits.is_a?(String) && digits.length >= 13 && digits.length <= 19

        sum = 0
        double = false
        (digits.length - 1).downto(0) do |idx|
          digit = digits.getbyte(idx) - 48
          return false if digit < 0 || digit > 9

          if double
            digit *= 2
            digit -= 9 if digit > 9
          end
          sum += digit
          double = !double
        end
        (sum % 10).zero?
      end

      private

      def handle_raise(tp)
        return if Thread.current[TRACE_GUARD_KEY]

        Thread.current[TRACE_GUARD_KEY] = true
        exc = tp.raised_exception
        return if exc.nil? || exc.frozen?
        return if exc.instance_variable_defined?(VARS_IVAR)

        binding_obj = safe_binding(tp)
        return if binding_obj.nil?

        exc.instance_variable_set(VARS_IVAR, collect_raw_vars(binding_obj))
      rescue Exception # rubocop:disable Lint/RescueException
        nil
      ensure
        Thread.current[TRACE_GUARD_KEY] = false
      end

      def safe_binding(tp)
        tp.binding
      rescue Exception # rubocop:disable Lint/RescueException
        nil
      end

      def collect_raw_vars(binding_obj)
        names = binding_obj.local_variables
        return {} unless names.is_a?(Array) && !names.empty?

        vars = {}
        names.first(MAX_VARS).each do |name|
          key = name.to_s
          if sensitive_name?(key)
            vars[key] = FILTERED_SENTINEL
          else
            vars[key] = read_local(binding_obj, name)
          end
        end
        vars
      rescue Exception # rubocop:disable Lint/RescueException
        {}
      end

      def read_local(binding_obj, name)
        binding_obj.local_variable_get(name)
      rescue Exception # rubocop:disable Lint/RescueException
        UNREADABLE_SENTINEL
      end

      def format_value(value)
        return FILTERED if FILTERED_SENTINEL.equal?(value)
        return '<unreadable>' if UNREADABLE_SENTINEL.equal?(value)

        inspected = safe_inspect(value)
        scrubbed = scrub_secrets(inspected)
        return FILTERED if contains_luhn_card?(scrubbed)

        scrubbed.length <= MAX_VALUE_LENGTH ? scrubbed : scrubbed[0, MAX_VALUE_LENGTH]
      rescue Exception # rubocop:disable Lint/RescueException
        '<unrepresentable>'
      end

      def safe_inspect(value)
        raw = if String === value && value.instance_of?(String) && value.length > MAX_INSPECT_STRING_LENGTH
                value[0, MAX_INSPECT_STRING_LENGTH].inspect
              else
                value.inspect
              end
        String === raw ? raw : raw.to_s
      rescue Exception # rubocop:disable Lint/RescueException
        begin
          klass = value.class.name
          klass ? "<unrepresentable #{klass}>" : '<unrepresentable>'
        rescue Exception # rubocop:disable Lint/RescueException
          '<unrepresentable>'
        end
      end

      def scrub_secrets(text)
        return text unless text.is_a?(String) && !text.empty?

        result = text.gsub(URI_USERINFO_RE) { "#{Regexp.last_match(1)}#{FILTERED}@" }
        result = result.gsub(QUERY_PARAM_RE) do |match|
          key = Regexp.last_match(2)
          sensitive_name?(key) ? "#{Regexp.last_match(1)}#{key}=#{FILTERED}" : match
        end
        result = result.gsub(QUOTED_KEY_KV_RE) do |match|
          key = Regexp.last_match(2)
          if sensitive_name?(key)
            q = Regexp.last_match(1)
            "#{q}#{key}#{q}#{Regexp.last_match(3)}#{FILTERED}"
          else
            match
          end
        end
        result = result.gsub(SYMBOL_ARROW_KV_RE) do |match|
          key = Regexp.last_match(2)
          if sensitive_name?(key)
            "#{Regexp.last_match(1)}:#{key}#{Regexp.last_match(3)}#{FILTERED}"
          else
            match
          end
        end
        result.gsub(IDENT_KV_RE) do |match|
          key = Regexp.last_match(3)
          if sensitive_name?(key)
            "#{Regexp.last_match(1)}#{Regexp.last_match(2)}#{key}#{Regexp.last_match(4)}#{FILTERED}"
          else
            match
          end
        end
      rescue Exception # rubocop:disable Lint/RescueException
        text
      end
    end
  end
end

Cronitor::LocalVariables.sync!
