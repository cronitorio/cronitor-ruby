# frozen_string_literal: true

module Cronitor
  module LocalVariables
    TRACE_GUARD_KEY = :__cronitor_local_vars_guard
    MAX_VARS = 50
    MAX_DETACH_DEPTH = 3
    MAX_DETACH_ITEMS = 10
    MAX_VALUE_LENGTH = 256
    MAX_INSPECT_STRING_LENGTH = 4096
    FILTERED = '[Filtered]'
    FILTERED_SENTINEL = Object.new.freeze
    UNREADABLE_SENTINEL = Object.new.freeze
    EMPTY_FORMATTED_ENTRY = [:formatted, {}.freeze].freeze

    SENSITIVE_SUBSTRING_RE =
      /(?:password|passwd|secret|token|api[_-]?key|credential|session|csrf|cookie|private[_-]?key|access[_-]?key|bearer|signature|authorization|auth[_-]?key|basic[_-]?auth|credit[_-]?card|pin[_-]?code|card[_-]?number)/i.freeze
    SENSITIVE_TOKEN_RE =
      /(?:\A|[^a-z0-9])(?:auth|jwt|dsn|card|cvv|cvc|iban|ssn|pin)(?:\z|[^a-z0-9])/i.freeze
    IPV4_RE = /(?<![\d.])(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?![\d.])/.freeze
    DIGIT_RUN_RE = /\d+(?:[ \-.]\d+)*/.freeze

    URI_USERINFO_RE = %r{([a-z][a-z0-9+.\-]*://)([^\s/@"'<>]+)@}i.freeze
    QUERY_PARAM_RE = /([?&])([A-Za-z0-9_.\-%]+)=([^&\s#"'>\]]*)/.freeze
    QUOTED_KEY_KV_RE =
      /(["'])([A-Za-z0-9_.\-]+)\1(\s*(?:=>|:)\s*)("(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|[^\s,})\]>&;#]+)/.freeze
    SYMBOL_ARROW_KV_RE =
      /(^|[\s{,(\[;<]):([A-Za-z_][A-Za-z0-9_]*)(\s*=>\s*)("(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|[^\s,})\]>&;#]+)/.freeze
    IDENT_KV_RE =
      /(^|[\s{,(\[;<"'])(@?)([A-Za-z_][A-Za-z0-9_]*)(\s*(?::(?![:\/])|=(?![=>]))\s*)("(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|[^\s,})\]>&;#"']+)/.freeze

    class DetachedValue
      attr_reader :text

      def initialize(text)
        @text = text
      end

      def inspect
        @text
      end
    end

    class FallbackWeakKeyMap
      def initialize
        @tokens = ObjectSpace::WeakMap.new
        @entries = {}
        @doomed = []
      end

      def [](key)
        token = @tokens[key]
        return nil if token.nil?

        sweep_doomed
        entry = @entries[key.object_id]
        return nil unless entry && entry[0].equal?(token)

        entry[1]
      end

      def []=(key, value)
        return nil if key.frozen?

        oid = key.object_id
        existing_token = @tokens[key]
        if existing_token
          entry = @entries[oid]
          if entry && entry[0].equal?(existing_token)
            entry[1] = value
            return value
          end
        end

        sweep_doomed
        token = Object.new
        @tokens[key] = token
        @entries[oid] = [token, value]
        ObjectSpace.define_finalizer(key, self.class.make_finalizer(@doomed, oid, token))
        value
      end

      def self.make_finalizer(doomed, oid, token)
        proc { doomed << [oid, token] }
      end

      def sweep_doomed
        return if @doomed.empty?

        @doomed.size.times do
          item = @doomed.shift
          break if item.nil?

          entry = @entries[item[0]]
          @entries.delete(item[0]) if entry && entry[0].equal?(item[1])
        end
      end

    end

    @mutex = Mutex.new
    @tracepoint = nil
    @locals_mutex = Mutex.new
    @locals_map = FallbackWeakKeyMap.new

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
        return nil if exc.nil?

        entry = with_mutex(@locals_mutex) { @locals_map[exc] }
        return nil if entry.nil?

        if entry[0] == :formatted
          formatted = entry[1]
          return formatted.empty? ? nil : formatted.dup
        end

        raw = entry[1]
        return nil unless raw.is_a?(Hash) && !raw.empty?

        formatted = {}
        raw.each do |key, value|
          formatted[key] = format_value(value)
        end
        with_mutex(@locals_mutex) { @locals_map[exc] = [:formatted, formatted] }
        formatted.dup
      rescue SignalException, SystemExit
        raise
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
        SENSITIVE_TOKEN_RE.match?(normalized)
      end

      def contains_luhn_card?(text)
        return false unless text.is_a?(String)
        return false if text.count('0-9') < 13

        cleaned = text.gsub(IPV4_RE) do |match|
          if Regexp.last_match(1).to_i <= 255 &&
             Regexp.last_match(2).to_i <= 255 &&
             Regexp.last_match(3).to_i <= 255 &&
             Regexp.last_match(4).to_i <= 255
            ','
          else
            match
          end
        end

        cleaned.scan(DIGIT_RUN_RE).each do |run|
          groups = run.split(/[ \-.]/)
          count = groups.length
          i = 0
          while i < count
            group = groups[i]
            if group.length >= 13 && group.length <= 19
              return true if luhn_valid?(group)

              i += 1
              next
            end

            unless group.length >= 3 && group.length <= 6
              i += 1
              next
            end

            digits = +group
            j = i + 1
            while j < count
              nxt = groups[j]
              break unless nxt.length >= 3 && nxt.length <= 6

              digits << nxt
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

      def with_mutex(mutex)
        entered = false
        mutex.synchronize do
          entered = true
          yield
        end
      rescue ThreadError
        raise if entered

        yield
      end

      def handle_raise(tp)
        return if Thread.current[TRACE_GUARD_KEY]

        Thread.current[TRACE_GUARD_KEY] = true
        exc = tp.raised_exception
        return if exc.nil? || exc.frozen?
        recorded = with_mutex(@locals_mutex) do
          @locals_map.sweep_doomed
          !@locals_map[exc].nil?
        end
        return if recorded

        binding_obj = safe_binding(tp)
        return if binding_obj.nil?

        raw = collect_raw_vars(binding_obj)
        entry = raw.empty? ? EMPTY_FORMATTED_ENTRY : [:raw, raw]
        with_mutex(@locals_mutex) { @locals_map[exc] = entry }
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
            value = read_local(binding_obj, name)
            vars[key] = detach_value(value)
          end
        end
        vars
      rescue Exception # rubocop:disable Lint/RescueException
        {}
      end

      def detach_value(value, depth = 0)
        case value
        when nil, true, false
          value
        when Integer, Float, Symbol
          return value if value.instance_of?(Integer) || value.instance_of?(Float) || value.instance_of?(Symbol)

          DetachedValue.new(placeholder_for(value))
        when String
          if value.instance_of?(String) && value.length > MAX_INSPECT_STRING_LENGTH
            prefix = value[0, MAX_INSPECT_STRING_LENGTH]
            String.new(prefix, encoding: prefix.encoding)
          else
            value.instance_of?(String) ? value : DetachedValue.new(placeholder_for(value))
          end
        when Array
          return DetachedValue.new('[...]') if depth >= MAX_DETACH_DEPTH || !value.instance_of?(Array)

          value.first(MAX_DETACH_ITEMS).map { |item| detach_value(item, depth + 1) }
        when Hash
          return DetachedValue.new('{...}') if depth >= MAX_DETACH_DEPTH || !value.instance_of?(Hash)

          copy = {}
          value.first(MAX_DETACH_ITEMS).each do |k, v|
            key = detach_value(k, depth + 1)
            copy[key] = detach_value(v, depth + 1) if key.instance_of?(String) || key.is_a?(Symbol) || key.is_a?(Numeric)
          end
          copy
        else
          DetachedValue.new(placeholder_for(value))
        end
      rescue SignalException, SystemExit
        raise
      rescue Exception # rubocop:disable Lint/RescueException
        DetachedValue.new('<unrepresentable>')
      end

      def placeholder_for(value)
        name = value.class.name
        name ? "#<#{name}>" : '<unrepresentable>'
      rescue Exception # rubocop:disable Lint/RescueException
        '<unrepresentable>'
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
      rescue SignalException, SystemExit
        raise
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
      rescue SignalException, SystemExit
        raise
      rescue Exception # rubocop:disable Lint/RescueException
        begin
          klass = value.class.name
          klass ? "<unrepresentable #{klass}>" : '<unrepresentable>'
        rescue SignalException, SystemExit
          raise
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
      rescue SignalException, SystemExit
        raise
      rescue Exception # rubocop:disable Lint/RescueException
        text
      end
    end
  end
end

Cronitor::LocalVariables.sync!
