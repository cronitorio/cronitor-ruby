# frozen_string_literal: true

require 'strscan'
require 'uri'

module Monitorio
  module Filtering
    FILTERED = '[Filtered]'
    MAX_DEPTH = 20
    DEFAULT_MAX_STRING_LENGTH = 512
    DEFAULT_MAX_ITEMS = 20

    SENSITIVE_SEGMENT_RE =
      /(?:\A|[^a-z0-9])(?:auth|jwt|dsn|card|cvv2?|cvc2?|iban|ssn|pin|pwd|passw(?:or)?d|passphrase|passcode|passkey|otp|totp|salt|crypt|certificate)(?:\z|[^a-z0-9])/i.freeze
    # A sensitive word must be a complete segment of the key: "pin" and "user_pin" match, "pinned" and
    # "author" do not.
    STRUCTURED_KEY_RE =
      /(?:\A|[^a-z0-9])(?:auth|jwt|dsn|card|cvv2?|cvc2?|iban|ssn|pin|pwd|pass|otp|totp|salt|crypt|certificate)(?:\z|[^a-z0-9])/i.freeze
    AUTH_SCHEME_RE = /\G(?:Bearer|Basic|Token)[ \t]+/i.freeze
    URL_SCHEME_RE = %r{\A[a-z][a-z0-9+.\-]*://}i.freeze
    URI_USERINFO_STRIP_RE = %r{([a-z][a-z0-9+.\-]*://)([^\s/@"'<>]+)@}i.freeze
    STARTED_QUERY_RE = /(\bStarted\s+[A-Z]+\s+"[^"?]*\?)([^"]*)(?=")/.freeze
    STARTED_IP_RE = /(\bStarted\s+[A-Z]+\s+"[^"]*"\s+for\s+)(\[?[0-9a-fA-F:.]+\]?)(?=\s|\z)/.freeze
    # An e-mail address, an IPv4 address and the two forms of an IPv6 address. Each pattern can only
    # start at the first character of a run, so the time to scan a text is linear in its length.
    EMAIL_RE = /(?<![A-Za-z0-9._%+\-])[A-Za-z0-9._%+\-]+@[A-Za-z0-9\-]+(?:\.[A-Za-z0-9\-]+)+/.freeze
    IPV4_RE = /(?<![\w.])(?:\d{1,3}\.){3}\d{1,3}(?!\w|\.\d)/.freeze
    IPV6_FULL_RE = /(?<![\w:.])(?:\h{1,4}:){7}\h{1,4}(?![\w:])/.freeze
    IPV6_SHORT_RE = /(?<![\w:.])(?:\h{1,4}(?::\h{1,4}){0,6})?::(?:\h{1,4}(?::\h{1,4}){0,6})?(?![\w:])/.freeze
    # The parts of an SQL text. A string in single quotes is read two times: with the standard rule
    # (only '' is a quote inside the string) and with the MySQL rule (a backslash also escapes).
    SQL_KEPT_RE = /[^'"`$[:alnum:]_]+|[[:alpha:]_][[:alnum:]_$]*|\$\d+|`[^`]*(?:`|\z)/.freeze
    SQL_NUMBER_RE = /\d+(?:\.\d+)?(?:[eE][+\-]?\d+)?[[:alnum:]_]*/.freeze
    SQL_STRING_RE = /'(?:[^']|'')*(?:'|\z)/m.freeze
    SQL_BACKSLASH_STRING_RE = /'(?:[^'\\]|''|\\.|\\\z)*(?:'|\z)/m.freeze
    SQL_QUOTED_NAME_RE = /"(?:[^"]|"")*(?:"|\z)/m.freeze
    SQL_NAME_RE = /\A"[[:alpha:]_][[:alnum:]_$]*"\z/.freeze
    SQL_DOLLAR_QUOTE_RE = /\$(?:[[:alpha:]_][[:alnum:]_]*)?\$/.freeze
    ACTIVE_JOB_ARGS_RE = /\s+with arguments:.*\z/m.freeze
    PARAMETERS_PREFIX_RE = /\bParameters:\s*/.freeze
    PARAMETERS_HASH_RE = /(\bParameters:\s*)\{.*$/.freeze
    KV_KEY_PREFIX_RE =
      /(?:(["'])([A-Za-z0-9_.\-]+)\1(\s*(?:=>|:)\s*))|(?:(^|[\s{,(\[;<]):([A-Za-z_][A-Za-z0-9_]*)(\s*=>\s*))|(?:(^|[\s{,(\[;<])([A-Za-z_][A-Za-z0-9_]*)(\s*(?:=>|:(?![:\/])|=(?![=>]))\s*))/.freeze
    INSPECT_CLASS_NAME = '(?:[[:alpha:]_][[:alnum:]_]*(?:::[[:alpha:]_][[:alnum:]_]*)*|#<Class:0x[0-9a-f]+>)'
    DEFAULT_INSPECT_IVARS_RE = /\A#<#{INSPECT_CLASS_NAME}:0x[0-9a-f]+\s@/i.freeze
    EMBEDDED_DEFAULT_INSPECT_RE = /#<(#{INSPECT_CLASS_NAME}):0x[0-9a-f]+\s@[^<>]*(?:<(?!#)[^<>]*>[^<>]*)*>/.freeze
    VALUE_DELIM_RE = /[\s,})\]>&;#]/.freeze
    BYTE_SCAN_ENCODINGS = [Encoding::UTF_8, Encoding::US_ASCII, Encoding::BINARY].freeze
    MAX_CACHED_KEYS = 10_000
    # Parameter names that hold a credential in a query string: the code of an OAuth callback or a
    # one-time password. As keys of other data (the code of an error) they are too common to filter.
    QUERY_CREDENTIAL_KEYS = %w[code otp pin ssn].freeze
    MAX_CACHED_KEY_LENGTH = 100

    @sensitive_keys = {}
    @sensitive_text_keys = {}

    class << self
      # The Rack middleware asks this for every header and query parameter of every request, and an
      # application has a small set of such names. The answer is kept per key.
      def sensitive_key?(key, free_text: false)
        return false if key.nil?

        str = key.to_s
        return sensitive_key_uncached?(str, free_text) if str.length > MAX_CACHED_KEY_LENGTH

        cache = free_text ? @sensitive_text_keys : @sensitive_keys
        cached = cache[str]
        return cached unless cached.nil?

        cache.clear if cache.size >= MAX_CACHED_KEYS
        cache[str] = sensitive_key_uncached?(str, free_text)
      rescue StandardError
        false
      end

      # True for a sensitive key and for the name of a query parameter that holds a one-time credential.
      def sensitive_query_key?(key)
        return true if sensitive_key?(key)

        QUERY_CREDENTIAL_KEYS.include?(key.to_s.downcase)
      rescue StandardError
        false
      end

      def sensitive_value?(value)
        value.is_a?(String) && LocalVariables.contains_luhn_card?(value)
      rescue StandardError
        false
      end

      def rails_parameter_filter
        return nil unless defined?(::ActiveSupport::ParameterFilter)
        return nil unless defined?(::Rails) && ::Rails.respond_to?(:application)

        app = ::Rails.application
        return nil unless app && app.respond_to?(:config)

        filters = app.config.filter_parameters
        return nil unless filters.is_a?(Array) && !filters.empty?

        begin
          ::ActiveSupport::ParameterFilter.new(filters, mask: FILTERED)
        rescue ArgumentError
          ::ActiveSupport::ParameterFilter.new(filters)
        end
      rescue StandardError
        nil
      end

      def filter_hash(hash, use_rails_filter: true, depth: 0, seen: nil, param_filter: nil, query: false)
        return {} unless hash.is_a?(Hash)
        return {} if depth >= MAX_DEPTH

        seen ||= {}.compare_by_identity
        return {} if seen[hash]

        param_filter ||= rails_parameter_filter if use_rails_filter
        working = use_rails_filter ? apply_rails_filter(hash, param_filter) : hash
        next_seen = seen.dup
        next_seen[hash] = true
        next_seen[working] = true unless working.equal?(hash)

        result = {}
        working.each do |key, value|
          next if key.nil?

          key_str = key.to_s
          result[key_str] = if query ? sensitive_query_key?(key_str) : sensitive_key?(key_str)
                              FILTERED
                            else
                              filter_value(value, use_rails_filter: false, depth: depth + 1, seen: next_seen,
                                                  query: query)
                            end
        end
        result
      rescue StandardError
        {}
      end

      def filter_value(value, use_rails_filter: true, depth: 0, seen: nil, param_filter: nil, query: false)
        return FILTERED if depth >= MAX_DEPTH

        param_filter ||= rails_parameter_filter if use_rails_filter
        case value
        when Hash
          filter_hash(value, use_rails_filter: use_rails_filter, depth: depth, seen: seen, param_filter: param_filter,
                             query: query)
        when Array
          seen ||= {}.compare_by_identity
          return [] if seen[value]

          next_seen = seen.dup
          next_seen[value] = true
          value.map do |item|
            filter_value(item, use_rails_filter: use_rails_filter, depth: depth + 1,
                               seen: next_seen, param_filter: param_filter, query: query)
          end
        when String
          sensitive_value?(value) ? FILTERED : value
        else
          value
        end
      rescue StandardError
        FILTERED
      end

      # Replaces the values of sensitive keys at any depth of a Hash or an Array. It is the filter for
      # data that the application gives to the SDK: tags, extra, contexts and breadcrumb data. Other
      # values are returned as they are.
      def filter_keys(value, depth = 0, seen = nil)
        return value unless value.is_a?(Hash) || value.is_a?(Array)
        return FILTERED if depth >= MAX_DEPTH

        seen ||= {}.compare_by_identity
        return FILTERED if seen[value]

        next_seen = seen.dup
        next_seen[value] = true
        return value.map { |item| filter_keys(item, depth + 1, next_seen) } if value.is_a?(Array)

        result = {}
        value.each do |key, val|
          next if key.nil?

          key_str = key.to_s
          result[key_str] = sensitive_key?(key_str) ? FILTERED : filter_keys(val, depth + 1, next_seen)
        end
        result
      rescue StandardError, SystemStackError
        FILTERED
      end

      def filter_and_truncate(value, max_length: DEFAULT_MAX_STRING_LENGTH, max_items: DEFAULT_MAX_ITEMS,
                              use_rails_filter: true, depth: 0, seen: nil, param_filter: nil)
        return FILTERED if depth >= MAX_DEPTH

        param_filter ||= rails_parameter_filter if use_rails_filter
        case value
        when Hash
          seen ||= {}.compare_by_identity
          return FILTERED if seen[value]

          working = use_rails_filter ? apply_rails_filter(value, param_filter) : value
          next_seen = seen.dup
          next_seen[value] = true
          next_seen[working] = true unless working.equal?(value)

          result = {}
          working.each_with_index do |(key, val), idx|
            break if idx >= max_items
            next if key.nil?

            key_str = key.to_s
            result[key_str] = if sensitive_key?(key_str)
                                FILTERED
                              else
                                filter_and_truncate(val, max_length: max_length, max_items: max_items,
                                                         use_rails_filter: false, depth: depth + 1, seen: next_seen)
                              end
          end
          result
        when Array
          seen ||= {}.compare_by_identity
          return [] if seen[value]

          next_seen = seen.dup
          next_seen[value] = true
          value.first(max_items).map do |item|
            filter_and_truncate(item, max_length: max_length, max_items: max_items,
                                      use_rails_filter: use_rails_filter, depth: depth + 1,
                                      seen: next_seen, param_filter: param_filter)
          end
        when String
          return FILTERED if sensitive_value?(value)

          truncate(value, max_length)
        when Integer, Float, TrueClass, FalseClass, NilClass
          value
        else
          filter_inspected_object(value, max_length: max_length)
        end
      rescue StandardError
        FILTERED
      end

      def filter_context(hash, use_rails_filter: true)
        return {} unless hash.is_a?(Hash)

        param_filter = use_rails_filter ? rails_parameter_filter : nil
        filtered = filter_context_value(hash, use_rails_filter: use_rails_filter, depth: 0,
                                              seen: nil, param_filter: param_filter)
        filtered.is_a?(Hash) ? filtered : {}
      rescue StandardError
        {}
      end

      # The query string of the request of the application. Without send_default_pii every parameter
      # keeps its name and loses its value. With it, the values of sensitive names are replaced.
      def filter_query_string(raw_query, use_rails_filter: true, pii: Monitorio.send_default_pii)
        return nil if raw_query.nil? || raw_query.to_s.empty?

        str = raw_query.to_s
        return mask_query_values(str) unless pii

        parsed = parse_query(str)
        if parsed.is_a?(Hash) && !parsed.empty?
          filtered = filter_hash(parsed, use_rails_filter: use_rails_filter, query: true)
          formatted = format_query_hash(filtered)
          return formatted.empty? ? nil : formatted
        end

        filter_raw_query_pairs(str)
      rescue StandardError
        filter_raw_query_pairs(raw_query.to_s)
      end

      def filter_path(raw_path, use_rails_filter: true, pii: Monitorio.send_default_pii)
        return nil if raw_path.nil?

        path_str = raw_path.to_s
        base, query = path_str.split('?', 2)
        return base if query.nil? || query.empty?

        filtered = filter_query_string(query, use_rails_filter: use_rails_filter, pii: pii)
        filtered ? "#{base}?#{filtered}" : base
      rescue StandardError
        raw_path.to_s.split('?', 2).first
      end

      # A URL without userinfo and without fragment, with the query filtered like a request query.
      def filter_url(raw_url, use_rails_filter: true, pii: Monitorio.send_default_pii)
        return raw_url unless raw_url.is_a?(String) && !raw_url.empty?

        str = raw_url.gsub(URI_USERINFO_STRIP_RE, '\1')
        base, query = str.split('#', 2).first.to_s.split('?', 2)
        return base.to_s if query.nil? || query.empty?

        filtered = filter_query_string(query, use_rails_filter: use_rails_filter, pii: pii)
        filtered ? "#{base}?#{filtered}" : base
      rescue StandardError
        FILTERED
      end

      # Removes secrets from a log line: URL credentials, values of sensitive keys and card numbers.
      # When send_default_pii is false it also removes the client IP and the query values of a Rails
      # "Started" line, the arguments of an ActiveJob line, the request parameters of a Rails
      # "Parameters:" line, and every e-mail address and IP address.
      def scrub_log_message(text, pii: Monitorio.send_default_pii)
        return text unless text.is_a?(String) && !text.empty?

        result = text.valid_encoding? ? text : text.scrub
        unless pii
          result = result.gsub(STARTED_QUERY_RE) { "#{Regexp.last_match(1)}#{mask_query_values(Regexp.last_match(2))}" }
          result = result.gsub(STARTED_IP_RE) { "#{Regexp.last_match(1)}#{FILTERED}" }
          result = result.sub(ACTIVE_JOB_ARGS_RE, '')
          result = result.gsub(PARAMETERS_HASH_RE) { "#{Regexp.last_match(1)}#{FILTERED}" }
        end
        result = scrub_text(result)
        pii ? result : mask_addresses(result)
      rescue StandardError
        FILTERED
      end

      # Replaces e-mail addresses and IP addresses in a text. An IPv6 address in the short form (with
      # "::") is replaced when one of its groups has a digit or when it has three groups or more, so a
      # constant path such as Dead::Beef stays.
      def mask_addresses(text)
        return text unless text.is_a?(String) && !text.empty?

        result = text.include?('@') ? text.gsub(EMAIL_RE, FILTERED) : text
        result = result.gsub(IPV4_RE, FILTERED) if result.include?('.')
        return result unless result.include?(':')

        result = result.gsub(IPV6_FULL_RE, FILTERED)
        result.gsub(IPV6_SHORT_RE) do |match|
          groups = match.split(':').reject(&:empty?)
          groups.length >= 3 || groups.any? { |group| group.match?(/\d/) } ? FILTERED : match
        end
      end

      # Removes secrets from free text: URL credentials, the values of sensitive keys and query
      # parameters, and card numbers. It is used for log lines, exception values and message text. It
      # does not remove e-mail or IP addresses.
      def scrub_text(text)
        return text unless text.is_a?(String) && !text.empty?

        # A pattern cannot read a text with bytes that are not valid in its encoding.
        text = text.scrub unless text.valid_encoding?
        result = text.gsub(URI_USERINFO_STRIP_RE) { "#{Regexp.last_match(1)}#{FILTERED}@" }
        result = result.gsub(LocalVariables::QUERY_PARAM_RE) do |match|
          key = Regexp.last_match(2)
          val = Regexp.last_match(3)
          if val != FILTERED && sensitive_query_key?(key)
            "#{Regexp.last_match(1)}#{key}=#{FILTERED}"
          else
            match
          end
        end
        param_filter = PARAMETERS_PREFIX_RE.match?(result) ? rails_parameter_filter : nil
        result = scrub_kv_pairs(result, param_filter)
        LocalVariables.scrub_luhn_cards(result)
      rescue StandardError
        FILTERED
      end

      # Removes secrets from the message of a ping that the SDK builds from an exception. With a limit
      # it keeps the end of the text. It reads some text in front of the limit, so it also removes a
      # secret that starts before the cut.
      def scrub_ping_message(text, max_length = nil)
        text = text.to_s
        return scrub_text(text) if max_length.nil?

        window = max_length + Breadcrumbs::SCRUB_MARGIN_BYTES
        scrubbed = scrub_text(text.length > window ? text[-window..-1] : text)
        scrubbed.length > max_length ? scrubbed[-max_length..-1] : scrubbed
      end

      # Replaces the string and numeric literals of an SQL text with "?". Names, keywords and
      # placeholders stay. A string in double quotes stays only when it reads like a name. When a
      # string in single quotes has a backslash before a quote, MySQL and PostgreSQL end it in
      # different places; the text then stops after that literal.
      def mask_sql_literals(sql)
        return sql unless sql.is_a?(String) && !sql.empty?
        return FILTERED unless sql.valid_encoding?

        out = +''
        scanner = StringScanner.new(sql)
        out << sql_token(scanner) until scanner.eos?
        out
      rescue StandardError
        FILTERED
      end

      # The types of job arguments, for an event that must not carry the values: "String", "Integer",
      # "Hash(2)" for a Hash with two keys, "Array(3)" for an Array with three items.
      def argument_types(args, max_items: DEFAULT_MAX_ITEMS)
        return [] unless args.is_a?(Array)

        args.first(max_items).map { |arg| argument_type(arg) }
      rescue StandardError
        []
      end

      # One token of an SQL statement: a name, a keyword or a placeholder as it is, "?" for a literal.
      def sql_token(scanner)
        if (kept = scanner.scan(SQL_KEPT_RE))
          kept
        elsif scanner.scan(SQL_NUMBER_RE)
          '?'
        elsif (name = scanner.scan(SQL_QUOTED_NAME_RE))
          SQL_NAME_RE.match?(name) ? name : '?'
        elsif scanner.check(SQL_STRING_RE)
          sql_string_token(scanner)
        elsif (tag = scanner.scan(SQL_DOLLAR_QUOTE_RE))
          scanner.terminate unless scanner.scan_until(Regexp.new(Regexp.escape(tag)))
          '?'
        else
          scanner.getch
        end
      end

      def sql_string_token(scanner)
        standard = scanner.check(SQL_STRING_RE)
        if standard.bytesize == scanner.check(SQL_BACKSLASH_STRING_RE).bytesize
          scanner.pos += standard.bytesize
        else
          scanner.terminate
        end
        '?'
      end

      # "a=1&b=2&flag" as "a=[Filtered]&b=[Filtered]&flag": the names stay, the values do not.
      def mask_query_values(str)
        str.split('&', -1).map do |segment|
          key, value = segment.split('=', 2)
          value.nil? || value.empty? ? segment : "#{key}=#{FILTERED}"
        end.join('&')
      end

      def parse_query(str)
        if defined?(::Rack::Utils) && ::Rack::Utils.respond_to?(:parse_nested_query)
          ::Rack::Utils.parse_nested_query(str)
        else
          params = {}
          URI.decode_www_form(str).each do |key, val|
            params[key] = if params.key?(key)
                            params[key].is_a?(Array) ? params[key] + [val] : [params[key], val]
                          else
                            val
                          end
          end
          params
        end
      rescue StandardError
        nil
      end

      def truncate(str, max_length)
        return str if str.length <= max_length

        str[0, max_length]
      end

      def safe_inspect(value)
        value.inspect
      rescue StandardError
        "<unrepresentable #{value.class.name}>"
      end

      private

      def sensitive_key_uncached?(str, free_text)
        return true if LocalVariables::SENSITIVE_SUBSTRING_RE.match?(str)
        return true if !free_text && LocalVariables.sensitive_name?(str)

        normalized = str.tr('- .', '___')
        if /[A-Z]/.match?(normalized)
          normalized = normalized.gsub(/([a-z\d])([A-Z])/, '\1_\2').gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2')
        end
        (free_text ? SENSITIVE_SEGMENT_RE : STRUCTURED_KEY_RE).match?(normalized)
      end

      def filter_context_value(value, use_rails_filter: true, depth: 0, seen: nil, param_filter: nil)
        return FILTERED if depth >= MAX_DEPTH

        case value
        when Hash
          seen ||= {}.compare_by_identity
          return FILTERED if seen[value]

          working = use_rails_filter ? apply_rails_filter(value, param_filter) : value
          next_seen = seen.dup
          next_seen[value] = true
          next_seen[working] = true unless working.equal?(value)

          result = {}
          working.each do |key, val|
            next if key.nil?

            key_str = key.to_s
            result[key_str] = if sensitive_key?(key_str) || rails_filtered_key?(key, param_filter)
                                FILTERED
                              else
                                filter_context_value(val, use_rails_filter: false, depth: depth + 1,
                                                          seen: next_seen, param_filter: param_filter)
                              end
          end
          result
        when Array
          seen ||= {}.compare_by_identity
          return [] if seen[value]

          next_seen = seen.dup
          next_seen[value] = true
          value.first(DEFAULT_MAX_ITEMS).map do |item|
            filter_context_value(item, use_rails_filter: use_rails_filter, depth: depth + 1,
                                       seen: next_seen, param_filter: param_filter)
          end
        when String
          sensitive_value?(value) ? FILTERED : value
        when Integer, Float, TrueClass, FalseClass, NilClass
          value
        when Symbol
          value.to_s
        when Struct
          if builtin_methods?(value, Struct, :inspect, :each_pair)
            if (next_seen = mark_seen(value, seen))
              filter_context_value(struct_to_hash(value), use_rails_filter: use_rails_filter, depth: depth + 1,
                                                           seen: next_seen, param_filter: param_filter)
            else
              '#<struct>'
            end
          else
            filter_inspected_object(value, param_filter: param_filter || rails_parameter_filter)
          end
        when Time
          value.respond_to?(:iso8601) ? value.iso8601 : value.to_s
        when URI::Generic
          filter_url(value.to_s)
        else
          if defined?(::Set) && value.is_a?(Set) && builtin_methods?(value, Set, :inspect, :to_a, :each)
            if (next_seen = mark_seen(value, seen))
              filter_context_value(Set.instance_method(:to_a).bind(value).call, use_rails_filter: use_rails_filter,
                                                                                depth: depth + 1, seen: next_seen,
                                                                                param_filter: param_filter)
            else
              '#<Set>'
            end
          elsif active_job_object?(value)
            summarize_active_job(value, param_filter: param_filter)
          elsif defined?(::Date) && value.is_a?(::Date)
            value.respond_to?(:iso8601) ? value.iso8601 : value.to_s
          elsif (hash = parameters_to_hash(value) || attributes_to_hash(value))
            filter_context_value(hash, use_rails_filter: true, depth: depth + 1,
                                       seen: seen, param_filter: param_filter)
          else
            filter_inspected_object(value, param_filter: param_filter || rails_parameter_filter)
          end
        end
      rescue StandardError
        FILTERED
      end

      def active_job_object?(value)
        return true if defined?(::ActiveJob::Base) && value.is_a?(::ActiveJob::Base)

        value.respond_to?(:job_id) && value.respond_to?(:queue_name) &&
          value.respond_to?(:arguments) && value.respond_to?(:perform)
      rescue StandardError
        false
      end

      def summarize_active_job(job, param_filter: nil)
        summary = { 'job_class' => job.class.name }
        job_id = safe_read_attr(job, :job_id)
        queue = safe_read_attr(job, :queue_name)
        summary['job_id'] = job_id unless job_id.nil?
        summary['queue'] = queue unless queue.nil?
        args = safe_read_attr(job, :arguments)
        return summary.compact unless args.is_a?(Array)

        if Monitorio.send_default_pii
          summary['arguments'] = args.first(DEFAULT_MAX_ITEMS).map do |arg|
            filter_and_truncate(arg, use_rails_filter: true, param_filter: param_filter)
          end
        else
          summary['argument_types'] = argument_types(args)
        end
        summary.compact
      rescue StandardError
        { 'job_class' => job.class.name }.compact
      end

      def argument_type(arg)
        case arg
        when Hash then "Hash(#{arg.size})"
        when Array then "Array(#{arg.size})"
        else safe_class_name(arg)
        end
      rescue StandardError
        'Object'
      end

      def safe_read_attr(obj, name)
        obj.respond_to?(name) ? obj.public_send(name) : nil
      rescue StandardError
        nil
      end

      def apply_rails_filter(hash, param_filter)
        return hash if param_filter.nil?

        filtered = param_filter.filter(hash)
        filtered.is_a?(Hash) ? filtered : hash
      rescue StandardError
        hash
      end

      def rails_filtered_key?(key, param_filter)
        return false if param_filter.nil? || key.nil?

        probe = 'monitorio_probe_value'
        if param_filter.respond_to?(:filter_param)
          param_filter.filter_param(key, probe) != probe
        else
          filtered = param_filter.filter(key => probe)
          filtered.is_a?(Hash) && filtered[key] != probe
        end
      rescue StandardError
        false
      end

      def parameters_to_hash(value)
        return nil unless defined?(::ActionController::Parameters) && value.is_a?(::ActionController::Parameters)
        return nil unless value.respond_to?(:to_unsafe_h)

        h = value.to_unsafe_h
        h.is_a?(Hash) ? h : nil
      rescue StandardError
        nil
      end

      def attributes_to_hash(value)
        return nil unless defined?(::ActiveModel::Model) && value.is_a?(::ActiveModel::Model)
        return nil unless value.respond_to?(:attributes)

        h = value.attributes
        h.is_a?(Hash) ? h : nil
      rescue StandardError
        nil
      end

      def builtin_methods?(value, owner, *names)
        klass = value.class
        names.all? { |name| klass.instance_method(name).owner == owner }
      rescue StandardError
        false
      end

      def mark_seen(value, seen)
        seen ||= {}.compare_by_identity
        return nil if seen[value]

        next_seen = seen.dup
        next_seen[value] = true
        next_seen
      end

      def struct_to_hash(value)
        hash = {}
        Struct.instance_method(:each_pair).bind(value).call { |name, member| hash[name.to_s] = member }
        hash
      end

      def safe_class_name(value)
        name = value.class.name
        name || 'Class'
      rescue StandardError
        'Class'
      end

      def filter_inspected_object(value, max_length: DEFAULT_MAX_STRING_LENGTH, param_filter: nil)
        inspected = safe_inspect(value)
        return "#<#{safe_class_name(value)}>" if DEFAULT_INSPECT_IVARS_RE.match?(inspected)

        inspected = inspected.gsub(EMBEDDED_DEFAULT_INSPECT_RE) { "#<#{Regexp.last_match(1)}>" }

        scrubbed = LocalVariables.scrub_secrets(inspected)
        scrubbed = scrub_kv_pairs(scrubbed, param_filter) if param_filter
        return FILTERED if sensitive_value?(scrubbed)

        truncate(scrubbed, max_length)
      end

      def already_filtered?(str, pos)
        return false unless str[pos, FILTERED.length] == FILTERED

        next_pos = pos + FILTERED.length
        next_pos >= str.length || VALUE_DELIM_RE.match?(str[next_pos])
      end

      # Scans the bytes of the text. Every character that the scanner looks for is ASCII, so the result
      # is the same as a scan by character, but an index into a String of bytes costs the same at every
      # position. A scan by character of a UTF-8 String counts from the start for each index, so the
      # time grew with the square of the length.
      def scrub_kv_pairs(text, param_filter)
        encoding = text.encoding
        bytewise = BYTE_SCAN_ENCODINGS.include?(encoding)
        str = bytewise ? text.b : text
        out = String.new(encoding: str.encoding)
        verdicts = {}
        idx = 0
        len = str.length

        while idx < len
          match = KV_KEY_PREFIX_RE.match(str, idx)
          if match.nil?
            out << str[idx..-1]
            break
          end

          key = match[2] || match[5] || match[8]
          key = key.force_encoding(encoding) if bytewise
          out << str[idx...match.begin(0)]
          out << match[0]

          val_start = match.end(0)
          sensitive = verdicts.fetch(key) do
            verdicts[key] = sensitive_key?(key, free_text: true) || rails_filtered_key?(key, param_filter)
          end
          if sensitive
            if already_filtered?(str, val_start)
              out << FILTERED
              idx = val_start + FILTERED.length
            else
              val_end = scan_value_end(str, val_start)
              if val_end > val_start
                out << FILTERED
                idx = val_end
              else
                idx = val_start
              end
            end
          else
            idx = val_start
          end
        end

        bytewise ? out.force_encoding(encoding) : out
      rescue StandardError
        text
      end

      def scan_value_end(str, pos)
        len = str.length
        return pos if pos >= len

        scheme_match = AUTH_SCHEME_RE.match(str, pos)
        if scheme_match
          after_scheme = scheme_match.end(0)
          token_end = scan_simple_value_end(str, after_scheme)
          return token_end if token_end > after_scheme
        end

        scan_simple_value_end(str, pos)
      end

      def scan_simple_value_end(str, pos)
        len = str.length
        return pos if pos >= len

        ch = str[pos]
        if ch == '{' || ch == '['
          close_ch = ch == '{' ? '}' : ']'
          depth = 0
          in_quote = nil
          i = pos
          while i < len
            c = str[i]
            if in_quote
              if c == '\\'
                i += 2
                next
              elsif c == in_quote
                in_quote = nil
              end
            elsif c == '"' || c == "'"
              in_quote = c
            elsif c == ch
              depth += 1
            elsif c == close_ch
              depth -= 1
              return i + 1 if depth.zero?
            end
            i += 1
          end
          len
        elsif ch == '"' || ch == "'"
          i = pos + 1
          while i < len
            c = str[i]
            if c == '\\'
              i += 2
              next
            elsif c == ch
              return i + 1
            end
            i += 1
          end
          len
        else
          str.index(VALUE_DELIM_RE, pos) || len
        end
      end

      def format_query_hash(hash, prefix = nil)
        parts = []
        hash.each do |key, value|
          full_key = prefix ? "#{prefix}[#{key}]" : key.to_s
          case value
          when Hash
            nested = format_query_hash(value, full_key)
            parts << nested unless nested.empty?
          when Array
            value.each do |item|
              if item.is_a?(Hash)
                nested = format_query_hash(item, "#{full_key}[]")
                parts << nested unless nested.empty?
              else
                parts << "#{full_key}[]=#{item}"
              end
            end
          when nil
            parts << full_key
          else
            parts << "#{full_key}=#{value}"
          end
        end
        parts.join('&')
      end

      def filter_raw_query_pairs(str)
        pairs = str.split('&').map do |segment|
          key, val = segment.split('=', 2)
          decoded_key = begin
            URI.decode_www_form_component(key.to_s)
          rescue StandardError
            key.to_s
          end
          if sensitive_query_key?(decoded_key)
            "#{key}=#{FILTERED}"
          elsif val.nil?
            key
          else
            decoded_val = begin
              URI.decode_www_form_component(val)
            rescue StandardError
              val
            end
            sensitive_value?(decoded_val) ? "#{key}=#{FILTERED}" : segment
          end
        end
        joined = pairs.join('&')
        joined.empty? ? nil : joined
      rescue StandardError
        nil
      end
    end
  end
end
