# frozen_string_literal: true

require 'uri'

module Cronitor
  module Filtering
    FILTERED = '[Filtered]'
    MAX_DEPTH = 10
    DEFAULT_MAX_STRING_LENGTH = 512
    DEFAULT_MAX_ITEMS = 20

    class << self
      def sensitive_key?(key)
        return false if key.nil?

        str = key.to_s
        return true if LocalVariables.sensitive_name?(str)

        normalized = str.tr('- .', '___')
        LocalVariables.sensitive_name?(normalized)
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

      def filter_hash(hash, use_rails_filter: true, depth: 0, seen: nil)
        return {} unless hash.is_a?(Hash)
        return {} if depth >= MAX_DEPTH

        seen ||= {}.compare_by_identity
        return {} if seen[hash]

        working = apply_rails_filter(hash, use_rails_filter && depth.zero?)
        next_seen = seen.dup
        next_seen[hash] = true
        next_seen[working] = true unless working.equal?(hash)

        result = {}
        working.each do |key, value|
          next if key.nil?

          key_str = key.to_s
          result[key_str] = if sensitive_key?(key_str)
                              FILTERED
                            else
                              filter_value(value, use_rails_filter: false, depth: depth + 1, seen: next_seen)
                            end
        end
        result
      rescue StandardError
        {}
      end

      def filter_value(value, use_rails_filter: true, depth: 0, seen: nil)
        return value if depth >= MAX_DEPTH

        case value
        when Hash
          filter_hash(value, use_rails_filter: use_rails_filter, depth: depth, seen: seen)
        when Array
          seen ||= {}.compare_by_identity
          return [] if seen[value]

          next_seen = seen.dup
          next_seen[value] = true
          value.map { |item| filter_value(item, use_rails_filter: use_rails_filter, depth: depth + 1, seen: next_seen) }
        when String
          sensitive_value?(value) ? FILTERED : value
        else
          value
        end
      rescue StandardError
        value
      end

      def filter_and_truncate(value, max_length: DEFAULT_MAX_STRING_LENGTH, max_items: DEFAULT_MAX_ITEMS,
                              use_rails_filter: true, depth: 0, seen: nil)
        return truncate(safe_inspect(value), max_length) if depth >= MAX_DEPTH

        case value
        when Hash
          seen ||= {}.compare_by_identity
          return FILTERED if seen[value]

          working = apply_rails_filter(value, use_rails_filter && depth.zero?)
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
                                      use_rails_filter: use_rails_filter, depth: depth + 1, seen: next_seen)
          end
        when String
          return FILTERED if sensitive_value?(value)

          truncate(value, max_length)
        when Integer, Float, TrueClass, FalseClass, NilClass
          value
        else
          inspected = safe_inspect(value)
          return FILTERED if sensitive_value?(inspected)

          truncate(inspected, max_length)
        end
      rescue StandardError
        '<unreadable>'
      end

      def filter_query_string(raw_query, use_rails_filter: true)
        return nil if raw_query.nil? || raw_query.to_s.empty?

        str = raw_query.to_s
        parsed = parse_query(str)
        if parsed.is_a?(Hash) && !parsed.empty?
          filtered = filter_hash(parsed, use_rails_filter: use_rails_filter)
          formatted = format_query_hash(filtered)
          return formatted.empty? ? nil : formatted
        end

        filter_raw_query_pairs(str)
      rescue StandardError
        filter_raw_query_pairs(raw_query.to_s)
      end

      def filter_path(raw_path, use_rails_filter: true)
        return nil if raw_path.nil?

        path_str = raw_path.to_s
        base, query = path_str.split('?', 2)
        return base if query.nil? || query.empty?

        filtered = filter_query_string(query, use_rails_filter: use_rails_filter)
        filtered ? "#{base}?#{filtered}" : base
      rescue StandardError
        raw_path.to_s.split('?', 2).first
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

      def apply_rails_filter(hash, enabled)
        return hash unless enabled

        param_filter = rails_parameter_filter
        return hash if param_filter.nil?

        filtered = param_filter.filter(hash)
        filtered.is_a?(Hash) ? filtered : hash
      rescue StandardError
        hash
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
          if sensitive_key?(decoded_key)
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
