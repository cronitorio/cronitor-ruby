# frozen_string_literal: true

module Cronitor
  class Scope
    USE_FIBER_STORAGE = Fiber.respond_to?(:[]) && Fiber.respond_to?(:[]=)
    ISOLATED_SCOPE_KEY = :__cronitor_isolated_scope

    BREADCRUMB_LEVELS = {
      'fatal' => 'fatal',
      'critical' => 'fatal',
      'error' => 'error',
      'warning' => 'warning',
      'warn' => 'warning',
      'info' => 'info',
      'debug' => 'debug'
    }.freeze

    class BreadcrumbBuffer
      def initialize(items = [])
        @mutex = Mutex.new
        @items = items.dup
      end

      def push(crumb)
        max = Cronitor.max_breadcrumbs
        return nil if max <= 0

        @mutex.synchronize do
          @items << crumb
          @items.shift(@items.length - max) if @items.length > max
        end
        crumb
      end
      alias << push

      def clear
        @mutex.synchronize { @items.clear }
      end

      def to_a
        @mutex.synchronize { @items.map(&:dup) }
      end

      def empty?
        @mutex.synchronize { @items.empty? }
      end

      def length
        @mutex.synchronize { @items.length }
      end
      alias size length

      def last
        @mutex.synchronize { @items.last }
      end

      def initialize_copy(original)
        super
        @mutex = Mutex.new
        @items = original.to_a
      end
    end

    class << self
      def global
        @global ||= new
      end

      def isolated
        if USE_FIBER_STORAGE
          Fiber[ISOLATED_SCOPE_KEY]
        else
          Thread.current[ISOLATED_SCOPE_KEY]
        end
      end

      def isolated=(scope)
        if USE_FIBER_STORAGE
          Fiber[ISOLATED_SCOPE_KEY] = scope
        else
          Thread.current[ISOLATED_SCOPE_KEY] = scope
        end
      end

      def current
        isolated || global
      end

      def with_scope
        return nil unless block_given?

        previous = isolated
        child = (previous || global).dup
        child.reset_override_markers! if previous.nil?
        self.isolated = child
        begin
          yield child
        ensure
          self.isolated = previous
        end
      end

      def reset_global!
        global.clear
      end

      def reset!
        self.isolated = nil
        global.clear
      end
    end

    attr_reader :breadcrumbs

    def initialize
      @mutex = Mutex.new
      @breadcrumbs = BreadcrumbBuffer.new
      reset_fields
    end

    def user
      @mutex.synchronize { @user.dup }
    end

    def tags
      @mutex.synchronize { @tags.dup }
    end

    def contexts
      @mutex.synchronize { @contexts.transform_values { |v| v.is_a?(Hash) ? v.dup : v } }
    end

    def extra
      @mutex.synchronize { @extra.dup }
    end

    def transaction
      @mutex.synchronize { @transaction }
    end

    def request
      @mutex.synchronize { @request ? deep_dup(@request) : nil }
    end

    def set_user(user)
      @mutex.synchronize do
        if user.nil?
          @user = {}
          @user_set = true
        elsif user.is_a?(Hash)
          @user = stringify_keys(user)
          @user_set = true
        end
        @user.dup
      end
    end

    def set_tag(key, value)
      return nil if key.nil?

      @mutex.synchronize { @tags[key.to_s] = value }
    end

    def set_tags(hash)
      return nil unless hash.is_a?(Hash)

      @mutex.synchronize do
        hash.each do |key, value|
          next if key.nil?

          @tags[key.to_s] = value
        end
      end
    end

    def set_context(name, context)
      return nil if name.nil?

      key = name.to_s
      @mutex.synchronize do
        if context.nil?
          @contexts.delete(key)
          @unset_contexts[key] = true
        elsif context.is_a?(Hash)
          @contexts[key] = stringify_keys(context)
          @unset_contexts.delete(key)
        end
      end
    end

    def set_extra(key, value)
      return nil if key.nil?

      @mutex.synchronize { @extra[key.to_s] = value }
    end

    def set_extras(hash)
      return nil unless hash.is_a?(Hash)

      @mutex.synchronize do
        hash.each do |key, value|
          next if key.nil?

          @extra[key.to_s] = value
        end
      end
    end

    def transaction=(name)
      @mutex.synchronize do
        @transaction = name.nil? ? nil : name.to_s
        @transaction_set = true
      end
    end

    def request=(req)
      @mutex.synchronize do
        @request = req.is_a?(Hash) ? deep_dup(req) : nil
        @request_set = true
      end
    end

    def add_breadcrumb(message = nil, category: nil, level: nil, type: nil, data: nil, timestamp: nil)
      return nil if message.nil? && category.nil?

      crumb = { 'timestamp' => normalize_timestamp(timestamp) }
      crumb['type'] = type.to_s unless type.nil?
      crumb['category'] = category.to_s unless category.nil?
      crumb['message'] = message.to_s unless message.nil?
      unless level.nil?
        normalized_level = BREADCRUMB_LEVELS[level.to_s.downcase]
        crumb['level'] = normalized_level || level.to_s
      end
      crumb['data'] = deep_dup(data) if data.is_a?(Hash)

      @breadcrumbs.push(crumb)
    end

    def clear_breadcrumbs
      @breadcrumbs.clear
    end

    def clear
      @mutex.synchronize { reset_fields }
      @breadcrumbs.clear
    end

    def reset_override_markers!
      @mutex.synchronize do
        @user_set = false
        @unset_contexts = {}
        @transaction_set = false
        @request_set = false
      end
    end

    def snapshot
      @mutex.synchronize do
        {
          user: @user.dup,
          user_set: @user_set,
          tags: @tags.dup,
          contexts: @contexts.transform_values { |v| v.is_a?(Hash) ? v.dup : v },
          unset_contexts: @unset_contexts.dup,
          extra: @extra.dup,
          breadcrumbs: @breadcrumbs.to_a,
          transaction: @transaction,
          transaction_set: @transaction_set,
          request: @request ? deep_dup(@request) : nil,
          request_set: @request_set
        }
      end
    end

    def initialize_copy(original)
      super
      snap = original.snapshot
      @mutex = Mutex.new
      @user = snap[:user]
      @user_set = snap[:user_set]
      @tags = snap[:tags]
      @contexts = snap[:contexts]
      @unset_contexts = snap[:unset_contexts]
      @extra = snap[:extra]
      @breadcrumbs = BreadcrumbBuffer.new(snap[:breadcrumbs])
      @transaction = snap[:transaction]
      @transaction_set = snap[:transaction_set]
      @request = snap[:request]
      @request_set = snap[:request_set]
    end

    private

    def reset_fields
      @user = {}
      @user_set = false
      @tags = {}
      @contexts = {}
      @unset_contexts = {}
      @extra = {}
      @transaction = nil
      @transaction_set = false
      @request = nil
      @request_set = false
    end

    def stringify_keys(hash)
      result = {}
      hash.each do |key, value|
        next if key.nil?

        result[key.to_s] = value
      end
      result
    end

    def deep_dup(value, depth = 0)
      return value if depth >= 10

      case value
      when Hash
        result = {}
        value.each { |k, v| result[k.is_a?(Symbol) ? k.to_s : k] = deep_dup(v, depth + 1) }
        result
      when Array
        value.map { |item| deep_dup(item, depth + 1) }
      else
        value
      end
    end

    def normalize_timestamp(value)
      case value
      when nil
        Time.now.to_f
      when Time, Numeric
        value.to_f
      else
        value.to_s
      end
    end
  end
end
