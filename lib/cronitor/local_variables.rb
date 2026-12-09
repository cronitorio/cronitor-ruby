# frozen_string_literal: true

module Cronitor
  module LocalVariables
    VARS_IVAR = :@__cronitor_local_vars
    TRACE_GUARD_KEY = :__cronitor_local_vars_guard
    MAX_VARS = 50
    MAX_VALUE_LENGTH = 256
    FILTERED = '[Filtered]'

    SENSITIVE_SUBSTRING_RE =
      /(?:password|passwd|secret|token|api_key|apikey|credential|session|csrf|cookie|private_key|access_key|bearer|signature)/i.freeze
    SENSITIVE_SEGMENT_RE =
      /(?:\A|_)(?:o?auth(?:orization)?|jwt|dsn|card|cvv|cvc|iban|ssn|pin)(?:s|\d+)?(?:\z|_)/i.freeze
    CARD_CANDIDATE_RE = /(?<!\d)(?:\d[ -]{0,2}){12,18}\d(?!\d)/.freeze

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
        Cronitor.logger&.warn("Cronitor could not toggle local variable capture: #{e}")
      end

      def for_exception(exc)
        return nil unless Cronitor.include_local_variables
        return nil unless exc.instance_variable_defined?(VARS_IVAR)

        vars = exc.instance_variable_get(VARS_IVAR)
        vars.is_a?(Hash) && !vars.empty? ? vars.dup : nil
      rescue StandardError
        nil
      end

      def sensitive_name?(name)
        str = name.to_s
        return true if SENSITIVE_SUBSTRING_RE.match?(str)

        snake = str.gsub(/([a-z\d])([A-Z])/, '\1_\2')
        SENSITIVE_SEGMENT_RE.match?(snake)
      end

      def contains_luhn_card?(text)
        return false unless text.is_a?(String)
        return false if text.count('0-9') < 13

        text.scan(CARD_CANDIDATE_RE).each do |candidate|
          digits = candidate.delete(' -')
          return true if luhn_valid?(digits)
        end

        all_digits = text.gsub(/\D/, '')
        all_digits.length >= 13 && all_digits.length <= 19 && luhn_valid?(all_digits)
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

        vars = extract_vars(binding_obj)
        exc.instance_variable_set(VARS_IVAR, vars)
      rescue StandardError
        nil
      ensure
        Thread.current[TRACE_GUARD_KEY] = false
      end

      def safe_binding(tp)
        tp.binding
      rescue StandardError
        nil
      end

      def extract_vars(binding_obj)
        names = binding_obj.local_variables
        return {} unless names.is_a?(Array) && !names.empty?

        vars = {}
        names.first(MAX_VARS).each do |name|
          key = name.to_s
          if sensitive_name?(key)
            vars[key] = FILTERED
          else
            vars[key] = format_value(binding_obj, name)
          end
        end
        vars
      rescue StandardError
        {}
      end

      def format_value(binding_obj, name)
        value = binding_obj.local_variable_get(name)
        inspected = safe_inspect(value)
        return FILTERED if contains_luhn_card?(inspected)

        inspected.length <= MAX_VALUE_LENGTH ? inspected : inspected[0, MAX_VALUE_LENGTH]
      rescue StandardError
        '<unreadable>'
      end

      def safe_inspect(value)
        value.inspect
      rescue StandardError
        "<unrepresentable #{value.class.name}>"
      end
    end
  end
end

Cronitor::LocalVariables.sync!
