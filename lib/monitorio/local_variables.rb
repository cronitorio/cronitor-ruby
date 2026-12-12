# frozen_string_literal: true

module Monitorio
  module LocalVariables
    TRACE_GUARD_KEY = :__monitorio_local_vars_guard
    MAX_VARS = 50
    MAX_DETACH_DEPTH = 3
    MAX_DETACH_ITEMS = 10
    MAX_DETACH_NODES = 300
    MAX_VALUE_LENGTH = 256
    MAX_INSPECT_STRING_LENGTH = 4096
    MAX_CACHED_NAMES = 10_000
    FILTERED = '[Filtered]'
    FILTERED_SENTINEL = Object.new.freeze
    UNREADABLE_SENTINEL = Object.new.freeze
    EMPTY_FORMATTED_ENTRY = [:formatted, {}.freeze].freeze

    SENSITIVE_SUBSTRING_RE =
      /(?:password|passwd|secret|token|api[_-]?key|credential|session|csrf|cookie|private[_-]?key|access[_-]?key|bearer|signature|authorization|pass(?:phrase|code|key)|auth[_-]?key|basic[_-]?auth|credit[_-]?card|pin[_-]?code|card[_-]?number)/i.freeze
    SENSITIVE_TOKEN_RE =
      /(?:\A|[^a-z0-9])(?:auth|jwt|dsn|card|cvv|cvc|iban|ssn|pin)(?:\z|[^a-z0-9])/i.freeze
    IPV4_RE = /(?<![\d.])(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?![\d.])/.freeze
    DIGIT_RUN_RE = /\d+(?:[ \-.]\d+)*/.freeze

    AUTH_SCHEME_PREFIX = '(?:(?i:Bearer|Basic|Token)[ \t]+)?'
    URI_USERINFO_RE = %r{([a-z][a-z0-9+.\-]*://)([^\s/@"'<>]+)@}i.freeze
    QUERY_PARAM_RE = /([?&])([A-Za-z0-9_.\-%]+)=(\[Filtered\]|[^&\s#"'>\]]*)/.freeze
    QUOTED_KEY_KV_RE =
      /(["'])([A-Za-z0-9_.\-]+)\1(\s*(?:=>|:)\s*)(\[Filtered\]|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|#{AUTH_SCHEME_PREFIX}[^\s,})\]>&;#]+)/.freeze
    SYMBOL_ARROW_KV_RE =
      /(^|[\s{,(\[;<]):([A-Za-z_][A-Za-z0-9_]*)(\s*=>\s*)(\[Filtered\]|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|#{AUTH_SCHEME_PREFIX}[^\s,})\]>&;#]+)/.freeze
    IDENT_KV_RE =
      /(^|[\s{,(\[;<"'])(@?)([A-Za-z_][A-Za-z0-9_]*)(\s*(?::(?![:\/])|=(?![=>]))\s*)(\[Filtered\]|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|#{AUTH_SCHEME_PREFIX}[^\s,})\]>&;#"']+)/.freeze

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
    @sensitive_locals = {}

    class << self
      def enabled?
        @mutex.synchronize { !@tracepoint.nil? && @tracepoint.enabled? }
      end

      def sync!
        should_enable = Monitorio.include_local_variables && Monitorio.ingest_key_configured?
        @mutex.synchronize do
          if should_enable
            @tracepoint ||= TracePoint.new(:raise) { |tp| handle_raise(tp) }
            @tracepoint.enable unless @tracepoint.enabled?
          elsif @tracepoint && @tracepoint.enabled?
            @tracepoint.disable
          end
        end
      rescue StandardError => e
        Monitorio.log_internal(:warn, "Monitorio could not toggle local variable capture: #{e}")
      end

      def for_exception(exc)
        return nil unless Monitorio.include_local_variables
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

      def scrub_luhn_cards(text)
        return text unless text.is_a?(String)
        return text if text.count('0-9') < 13

        text.gsub(DIGIT_RUN_RE) { |run| contains_luhn_card?(run) ? FILTERED : run }
      rescue Exception # rubocop:disable Lint/RescueException
        text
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

        budget = [0, MAX_DETACH_NODES]
        raw = collect_raw_vars(binding_obj, budget)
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

      def collect_raw_vars(binding_obj, budget)
        names = binding_obj.local_variables
        return {} unless names.is_a?(Array) && !names.empty?

        vars = {}
        selected = names.first(MAX_VARS)
        selected.each_with_index do |name, idx|
          key = name.to_s
          if sensitive_local?(name, key)
            vars[key] = FILTERED_SENTINEL
          else
            value = read_local(binding_obj, name)
            remaining = MAX_DETACH_NODES - budget[0]
            budget[1] = budget[0] + remaining / (selected.size - idx)
            vars[key] = detach_value(value, 0, budget)
          end
        end
        vars
      rescue Exception # rubocop:disable Lint/RescueException
        {}
      end

      # sensitive_name? runs three regular expressions. A program has a fixed set of local variable
      # names, so the answer is kept per name. The hook runs for every raise.
      def sensitive_local?(name, key)
        cached = @sensitive_locals[name]
        return cached unless cached.nil?

        @sensitive_locals = {} if @sensitive_locals.size >= MAX_CACHED_NAMES
        @sensitive_locals[name] = sensitive_name?(key)
      end

      def detach_value(value, depth = 0, budget = nil)
        if budget
          return DetachedValue.new('<truncated>') if budget[0] >= budget[1]

          budget[0] += 1
        end

        case value
        when NilClass
          return value
        when TrueClass, FalseClass
          return value if value.instance_of?(TrueClass) || value.instance_of?(FalseClass)
        when Integer, Float, Symbol
          return value if value.instance_of?(Integer) || value.instance_of?(Float) || value.instance_of?(Symbol)
        when String
          return STRING_SLICE.bind(value).call(0, MAX_INSPECT_STRING_LENGTH) if value.instance_of?(String)
          return detached_text(STRING_TO_STR.bind(value).call) if builtin_method?(value, :to_str, String)
        when Array
          if value.instance_of?(Array) || builtin_method?(value, :to_ary, Array)
            return DetachedValue.new('[...]') if depth >= MAX_DETACH_DEPTH

            return detach_array(value, depth, budget)
          end
        when Hash
          if value.instance_of?(Hash) || builtin_method?(value, :to_hash, Hash)
            return DetachedValue.new('{...}') if depth >= MAX_DETACH_DEPTH

            return detach_hash(value, depth, budget)
          end
        when Struct
          return detach_struct(value, depth, budget) if builtin_method?(value, :to_a, Struct)
        when Range
          return detach_range(value, depth, budget) if builtin_method?(value, :begin, Range)
        when Exception
          return detach_exception(value)
        else
          if defined?(::Set) && Set === value && builtin_method?(value, :each, Set)
            return DetachedValue.new('#<Set>') if depth >= MAX_DETACH_DEPTH

            return detach_set(value, depth, budget)
          end

          core = readable_core_value(value)
          return core if core
        end
        detach_object(value)
      rescue SignalException, SystemExit
        raise
      rescue Exception # rubocop:disable Lint/RescueException
        DetachedValue.new('<unrepresentable>')
      end

      STRING_TO_STR = String.instance_method(:to_str)
      ARRAY_EACH = Array.instance_method(:each)
      ARRAY_SIZE = Array.instance_method(:size)
      HASH_EACH = Hash.instance_method(:each)
      HASH_SIZE = Hash.instance_method(:size)
      STRUCT_TO_A = Struct.instance_method(:to_a)
      STRUCT_MEMBERS = Struct.instance_method(:members)
      RANGE_BEGIN = Range.instance_method(:begin)
      RANGE_END = Range.instance_method(:end)
      RANGE_EXCLUDE_END = Range.instance_method(:exclude_end?)

      def builtin_method?(value, name, owner)
        value.class.instance_method(name).owner == owner
      rescue StandardError
        false
      end

      STRING_SLICE = String.instance_method(:[])
      STRING_ENCODING = String.instance_method(:encoding)

      def detached_text(text)
        String.new(STRING_SLICE.bind(text).call(0, MAX_INSPECT_STRING_LENGTH), encoding: STRING_ENCODING.bind(text).call)
      end

      def detach_array(value, depth, budget)
        size = ARRAY_SIZE.bind(value).call
        copy = []
        ARRAY_EACH.bind(value).call do |item|
          break if copy.size >= MAX_DETACH_ITEMS

          copy << detach_value(item, depth + 1, budget)
        end
        copy << DetachedValue.new("\u2026(+#{size - MAX_DETACH_ITEMS} more)") if size > MAX_DETACH_ITEMS
        copy
      end

      def detach_hash(value, depth, budget)
        size = HASH_SIZE.bind(value).call
        copy = {}
        HASH_EACH.bind(value).call do |k, v|
          break if copy.size >= MAX_DETACH_ITEMS

          key = detach_value(k, depth + 1, budget)
          key = format_detached(key) if key.is_a?(Array) || key.is_a?(Hash)
          unless key.instance_of?(String) || key.is_a?(Symbol) || key.is_a?(Numeric) || key.is_a?(DetachedValue)
            key = DetachedValue.new(placeholder_for(k))
          end
          copy[key] = detach_value(v, depth + 1, budget)
        end
        copy[DetachedValue.new("\u2026(+#{size - MAX_DETACH_ITEMS} more)")] = nil if size > MAX_DETACH_ITEMS
        copy
      end

      def detach_struct(value, depth, budget)
        return DetachedValue.new('#<struct>') if depth >= MAX_DETACH_DEPTH

        name = value.class.name
        members = STRUCT_MEMBERS.bind(value).call
        values = STRUCT_TO_A.bind(value).call
        parts = members.first(MAX_DETACH_ITEMS).each_with_index.map do |member, idx|
          "#{member}=#{format_detached(detach_value(values[idx], depth + 1, budget))}"
        end
        parts << "\u2026(+#{members.size - MAX_DETACH_ITEMS} more)" if members.size > MAX_DETACH_ITEMS
        DetachedValue.new("#<struct #{name}#{' ' unless parts.empty?}#{parts.join(', ')}>")
      end

      def detach_exception(value)
        DetachedValue.new(placeholder_for(value))
      end

      # Any object that is not a core value or container. Only the class name is kept. The instance
      # variables are not read: a model object holds its database row there, and reading them would
      # send the row and go around the filters of the object's own inspect.
      def detach_object(value)
        DetachedValue.new(placeholder_for(value))
      end

      def set_each
        @set_each ||= Set.instance_method(:each)
      end

      def set_size
        @set_size ||= Set.instance_method(:size)
      end

      def detach_set(value, depth, budget)
        items = []
        set_each.bind(value).call do |item|
          break if items.size >= MAX_DETACH_ITEMS

          items << format_detached(detach_value(item, depth + 1, budget))
        end
        size = set_size.bind(value).call
        items << "\u2026(+#{size - MAX_DETACH_ITEMS} more)" if size > MAX_DETACH_ITEMS
        DetachedValue.new("Set[#{items.join(', ')}]")
      end

      def detach_range(value, depth, budget)
        b = RANGE_BEGIN.bind(value).call
        e = RANGE_END.bind(value).call
        return DetachedValue.new(placeholder_for(value)) unless primitive?(b) && primitive?(e)

        excl = RANGE_EXCLUDE_END.bind(value).call
        DetachedValue.new("#{format_detached(detach_value(b, depth + 1, budget))}#{excl ? '...' : '..'}#{format_detached(detach_value(e, depth + 1, budget))}")
      end

      def primitive?(value)
        NilClass === value || TrueClass === value || FalseClass === value || Integer === value || Float === value ||
          Symbol === value || String === value
      end

      def format_detached(value)
        case value
        when String
          value.inspect
        when Array
          "[#{value.map { |item| format_detached(item) }.join(', ')}]"
        when Hash
          "{#{value.map { |k, v| v.nil? && k.is_a?(DetachedValue) && k.text.start_with?("\u2026") ? k.text : "#{format_detached(k)}=>#{format_detached(v)}" }.join(', ')}}"
        when DetachedValue
          value.text
        else
          value.inspect
        end
      end

      def readable_core_inspects
        @readable_core_inspects ||= begin
          entries = []
          [%w[BigDecimal BigDecimal], %w[Date Date], %w[DateTime DateTime], %w[Pathname Pathname],
           %w[URI Generic]].each do |const_path, _owner_name|
            next unless Object.const_defined?(const_path)

            klass = Object.const_get(const_path)
            owner = const_path == 'URI' ? URI::Generic : klass
            entries << [klass, owner, owner.instance_method(:inspect)]
          end
          entries.freeze
        end
      end

      def readable_core_value(value)
        klass = value.class
        direct = klass == Rational || klass == Complex || klass == Time
        entry = readable_core_inspects.find { |k, _o, _m| klass <= k }
        return nil unless direct || entry

        owner = entry ? entry[1] : klass
        return nil unless klass.instance_method(:inspect).owner == owner

        inspect_method = entry ? entry[2] : klass.instance_method(:inspect)
        text = inspect_method.bind(value).call
        return nil unless text.instance_of?(String)

        DetachedValue.new(String.new(STRING_SLICE.bind(text).call(0, MAX_INSPECT_STRING_LENGTH), encoding: STRING_ENCODING.bind(text).call))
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

      public


      def scrub_secrets(text)
        return text unless text.is_a?(String) && !text.empty?

        result = text.gsub(URI_USERINFO_RE) { "#{Regexp.last_match(1)}#{FILTERED}@" }
        result = result.gsub(QUERY_PARAM_RE) do |match|
          key = Regexp.last_match(2)
          val = Regexp.last_match(3)
          if val != FILTERED && sensitive_name?(key)
            "#{Regexp.last_match(1)}#{key}=#{FILTERED}"
          else
            match
          end
        end
        result = result.gsub(QUOTED_KEY_KV_RE) do |match|
          key = Regexp.last_match(2)
          val = Regexp.last_match(4)
          if val != FILTERED && sensitive_name?(key)
            q = Regexp.last_match(1)
            "#{q}#{key}#{q}#{Regexp.last_match(3)}#{FILTERED}"
          else
            match
          end
        end
        result = result.gsub(SYMBOL_ARROW_KV_RE) do |match|
          key = Regexp.last_match(2)
          val = Regexp.last_match(4)
          if val != FILTERED && sensitive_name?(key)
            "#{Regexp.last_match(1)}:#{key}#{Regexp.last_match(3)}#{FILTERED}"
          else
            match
          end
        end
        result.gsub(IDENT_KV_RE) do |match|
          key = Regexp.last_match(3)
          val = Regexp.last_match(5)
          if val != FILTERED && sensitive_name?(key)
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

Monitorio::LocalVariables.sync!
