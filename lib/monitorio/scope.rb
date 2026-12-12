# frozen_string_literal: true

module Monitorio
  class Scope
    USE_FIBER_STORAGE = Fiber.respond_to?(:[]) && Fiber.respond_to?(:[]=)
    ISOLATED_SCOPE_KEY = :__monitorio_isolated_scope
    INHERITED_SCOPE_KEY = :__monitorio_inherited_scope
    THREAD_ACTIVE_SCOPE_KEY = :__monitorio_thread_active_scope
    MAX_BREADCRUMB_MESSAGE_BYTES = 8 * 1024
    MAX_BREADCRUMB_DATA_VALUE_BYTES = 2 * 1024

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
        max = Monitorio.max_breadcrumbs
        if max <= 0
          with_lock { @items.clear }
          return nil
        end

        with_lock do
          @items << crumb
          @items.shift(@items.length - max) if @items.length > max
        end
        crumb
      end
      alias << push

      def clear
        with_lock { @items.clear }
      end

      def to_a
        max = Monitorio.max_breadcrumbs
        return [] if max <= 0

        with_lock do
          slice = @items.length > max ? @items.last(max) : @items
          slice.map(&:dup)
        end
      end

      def empty?
        max = Monitorio.max_breadcrumbs
        return true if max <= 0

        with_lock { @items.empty? }
      end

      def length
        max = Monitorio.max_breadcrumbs
        return 0 if max <= 0

        with_lock do
          len = @items.length
          len > max ? max : len
        end
      end
      alias size length

      def last
        max = Monitorio.max_breadcrumbs
        return nil if max <= 0

        with_lock { @items.last }
      end

      def initialize_copy(original)
        super
        @mutex = Mutex.new
        @items = original.to_a
      end

      private

      def with_lock
        entered = false
        @mutex.synchronize do
          entered = true
          yield
        end
      rescue ThreadError
        raise if entered

        yield
      end
    end

    @fiber_switch_mutex = Mutex.new
    @fiber_switch_depth = 0
    @fiber_switch_tp = nil

    class << self
      def global
        @global ||= new
      end

      def isolated
        if USE_FIBER_STORAGE
          raw = Fiber[ISOLATED_SCOPE_KEY]
          live = live_scope(raw)
          Fiber[ISOLATED_SCOPE_KEY] = live unless live.equal?(raw)
          return live
        end

        resolve_fiber_scope
      end

      def isolated=(scope)
        if USE_FIBER_STORAGE
          Fiber[ISOLATED_SCOPE_KEY] = scope
        else
          Thread.current[ISOLATED_SCOPE_KEY] = scope
          Thread.current[INHERITED_SCOPE_KEY] = nil if scope.nil?
          Thread.current.thread_variable_set(THREAD_ACTIVE_SCOPE_KEY, live_scope(scope))
        end
      end

      def current
        isolated || global
      end

      def with_scope
        return nil unless block_given?

        entry = push_scope
        return yield(isolated || global) if entry.nil?

        begin
          yield entry[1]
        ensure
          pop_scope(entry)
        end
      end

      # Opens an isolated child scope without a block. Returns what pop_scope needs, or nil when the
      # child scope could not be made. Every push_scope needs one pop_scope, in an ensure.
      def push_scope
        previous = isolated
        child = begin
          scope = (previous || global).dup
          scope.reset_override_markers! if previous.nil?
          scope.parent = previous
          scope
        rescue StandardError => e
          Monitorio.log_internal(:warn, "Monitorio could not create an isolated scope: #{e}")
          nil
        end
        return nil if child.nil?

        tracking = !USE_FIBER_STORAGE && acquire_fiber_switch_tracking
        self.isolated = child
        [previous, child, tracking]
      end

      def pop_scope(entry)
        return nil if entry.nil?

        previous, child, tracking = entry
        child.close!
        self.isolated = previous
        release_fiber_switch_tracking if tracking
        nil
      end

      def reset_global!
        global.clear
      end

      def reset!
        self.isolated = nil
        global.clear
      end

      private

      def live_scope(scope)
        live = scope
        live = live.parent while live && live.closed?
        live
      end

      def resolve_fiber_scope
        raw_own = Thread.current[ISOLATED_SCOPE_KEY]
        own = live_scope(raw_own)
        Thread.current[ISOLATED_SCOPE_KEY] = own unless own.equal?(raw_own)
        return own unless own.nil?

        raw_inherited = Thread.current[INHERITED_SCOPE_KEY]
        inherited = live_scope(raw_inherited)
        Thread.current[INHERITED_SCOPE_KEY] = inherited unless inherited.equal?(raw_inherited)
        inherited
      end

      def acquire_fiber_switch_tracking
        @fiber_switch_mutex.synchronize do
          @fiber_switch_depth += 1
          if @fiber_switch_depth == 1
            @fiber_switch_tp ||= TracePoint.new(:fiber_switch) do
              handle_fiber_switch(caller_locations(1, 1).empty?)
            end
            @fiber_switch_tp.enable unless @fiber_switch_tp.enabled?
          end
        end
        true
      rescue ThreadError
        false
      end

      def release_fiber_switch_tracking
        @fiber_switch_mutex.synchronize do
          @fiber_switch_depth -= 1 if @fiber_switch_depth > 0
          @fiber_switch_tp.disable if @fiber_switch_depth == 0 && @fiber_switch_tp && @fiber_switch_tp.enabled?
        end
      rescue ThreadError
        nil
      end

      def handle_fiber_switch(brand_new)
        if brand_new && Thread.current[ISOLATED_SCOPE_KEY].nil? && Thread.current[INHERITED_SCOPE_KEY].nil?
          caller_scope = live_scope(Thread.current.thread_variable_get(THREAD_ACTIVE_SCOPE_KEY))
          Thread.current[INHERITED_SCOPE_KEY] = caller_scope unless caller_scope.nil?
        end
        Thread.current.thread_variable_set(THREAD_ACTIVE_SCOPE_KEY, resolve_fiber_scope)
      rescue StandardError
        nil
      end
    end

    attr_reader :breadcrumbs
    attr_accessor :parent

    def initialize
      @mutex = Mutex.new
      @breadcrumbs = BreadcrumbBuffer.new
      @closed = false
      @parent = nil
      reset_fields
    end

    def close!
      @closed = true
    end

    def closed?
      @closed == true
    end

    def user
      with_lock { @user.dup }
    end

    def tags
      with_lock { @tags.dup }
    end

    def contexts
      with_lock { @contexts.transform_values { |v| v.is_a?(Hash) ? v.dup : v } }
    end

    def extra
      with_lock { @extra.dup }
    end

    def transaction
      with_lock { current_transaction }
    end

    def request
      with_lock { @request ? deep_dup(@request) : nil }
    end

    def set_user(user)
      with_lock do
        if user.nil?
          @user = {}
          @user_set = true
        elsif user.is_a?(Hash)
          @user = stringify_keys(user)
          @user_set = true
        end
        @user.dup
      end
    rescue StandardError => e
      scope_change_failed(e)
    end

    def set_tag(key, value)
      return nil if key.nil?

      with_lock { @tags[key.to_s] = value }
    rescue StandardError => e
      scope_change_failed(e)
    end

    def set_tags(hash)
      return nil unless hash.is_a?(Hash)

      with_lock do
        hash.each do |key, value|
          next if key.nil?

          @tags[key.to_s] = value
        end
      end
    rescue StandardError => e
      scope_change_failed(e)
    end

    def set_context(name, context)
      return nil if name.nil?

      key = name.to_s
      with_lock do
        if context.nil?
          @contexts.delete(key)
          @unset_contexts[key] = true
        elsif context.is_a?(Hash)
          @contexts[key] = stringify_keys(context)
          @unset_contexts.delete(key)
        end
      end
    rescue StandardError => e
      scope_change_failed(e)
    end

    def set_extra(key, value)
      return nil if key.nil?

      with_lock { @extra[key.to_s] = value }
    rescue StandardError => e
      scope_change_failed(e)
    end

    def set_extras(hash)
      return nil unless hash.is_a?(Hash)

      with_lock do
        hash.each do |key, value|
          next if key.nil?

          @extra[key.to_s] = value
        end
      end
    rescue StandardError => e
      scope_change_failed(e)
    end

    def transaction=(name)
      with_lock do
        @transaction = name.nil? ? nil : name.to_s
        @transaction_set = true
        @transaction_source = nil
      end
    rescue StandardError => e
      scope_change_failed(e)
    end

    def request=(req)
      with_lock do
        @request = req.is_a?(Hash) ? deep_dup(req) : nil
        @request_set = true
      end
    end

    def add_breadcrumb(message = nil, category: nil, level: nil, type: nil, data: nil, timestamp: nil)
      return nil if message.nil? && category.nil?

      crumb = { 'timestamp' => normalize_timestamp(timestamp) }
      crumb['type'] = breadcrumb_text(type) unless type.nil?
      crumb['category'] = breadcrumb_text(category) unless category.nil?
      crumb['message'] = truncate_bytes(breadcrumb_text(message), MAX_BREADCRUMB_MESSAGE_BYTES) unless message.nil?
      unless level.nil?
        level_text = breadcrumb_text(level)
        crumb['level'] = BREADCRUMB_LEVELS[level_text.downcase] || level_text
      end
      crumb['data'] = sanitize_breadcrumb_data(data) if data.is_a?(Hash)

      @breadcrumbs.push(crumb)
    rescue StandardError, SystemStackError => e
      scope_change_failed(e)
    end

    def clear_breadcrumbs
      @breadcrumbs.clear
    end

    # For integrations. The callable returns a better name for the transaction when it knows one, for
    # example the route pattern of the request, or nil. The scope asks it each time the transaction
    # is read, until the application or the integration sets a transaction.
    def transaction_source=(callable)
      with_lock { @transaction_source = callable }
    end

    def clear
      with_lock { reset_fields }
      @breadcrumbs.clear
    end

    def reset_override_markers!
      with_lock do
        @user_set = false
        @unset_contexts = {}
        @transaction_set = false
        @request_set = false
      end
    end

    def snapshot
      with_lock do
        {
          user: @user.dup,
          user_set: @user_set,
          tags: @tags.dup,
          contexts: @contexts.transform_values { |v| v.is_a?(Hash) ? v.dup : v },
          unset_contexts: @unset_contexts.dup,
          extra: @extra.dup,
          breadcrumbs: @breadcrumbs.to_a,
          transaction: current_transaction,
          transaction_set: @transaction_set,
          transaction_source: @transaction_source,
          request: @request ? deep_dup(@request) : nil,
          request_set: @request_set
        }
      end
    end

    def initialize_copy(original)
      super
      snap = original.snapshot
      @mutex = Mutex.new
      @closed = false
      @parent = nil
      @user = snap[:user]
      @user_set = snap[:user_set]
      @tags = snap[:tags]
      @contexts = snap[:contexts]
      @unset_contexts = snap[:unset_contexts]
      @extra = snap[:extra]
      @breadcrumbs = BreadcrumbBuffer.new(snap[:breadcrumbs])
      @transaction = snap[:transaction]
      @transaction_set = snap[:transaction_set]
      @transaction_source = snap[:transaction_source]
      @request = snap[:request]
      @request_set = snap[:request_set]
    end

    private

    def with_lock
      entered = false
      @mutex.synchronize do
        entered = true
        yield
      end
    rescue ThreadError
      raise if entered

      yield
    end

    def current_transaction
      return @transaction if @transaction_source.nil?

      name = @transaction_source.call
      name.nil? || name.to_s.empty? ? @transaction : name.to_s
    rescue StandardError
      @transaction
    end

    def reset_fields
      @user = {}
      @user_set = false
      @tags = {}
      @contexts = {}
      @unset_contexts = {}
      @extra = {}
      @transaction = nil
      @transaction_set = false
      @transaction_source = nil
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

    def sanitize_breadcrumb_data(hash)
      result = {}
      hash.each do |k, v|
        next if k.nil?

        result[k.to_s] = sanitize_breadcrumb_value(v, 0)
      end
      result
    end

    # to_s of a very deep Array or Hash overflows the stack (see Ingest.safe_inspect).
    def breadcrumb_text(value)
      Ingest.too_deep?(value) ? '<unrepresentable>' : value.to_s
    end

    def sanitize_breadcrumb_value(value, depth)
      return '<unrepresentable>' if depth >= 10 && Ingest.too_deep?(value)

      case value
      when Integer, Float, TrueClass, FalseClass, NilClass
        value
      when String
        truncate_bytes(value, MAX_BREADCRUMB_DATA_VALUE_BYTES)
      when Symbol
        truncate_bytes(value.to_s, MAX_BREADCRUMB_DATA_VALUE_BYTES)
      when Hash
        return truncate_bytes(value.to_s, MAX_BREADCRUMB_DATA_VALUE_BYTES) if depth >= 10

        result = {}
        value.each do |k, v|
          next if k.nil?

          result[k.to_s] = sanitize_breadcrumb_value(v, depth + 1)
        end
        result
      when Array
        return truncate_bytes(value.to_s, MAX_BREADCRUMB_DATA_VALUE_BYTES) if depth >= 10

        value.map { |item| sanitize_breadcrumb_value(item, depth + 1) }
      else
        truncate_bytes(value.to_s, MAX_BREADCRUMB_DATA_VALUE_BYTES)
      end
    rescue StandardError, SystemStackError
      '<unrepresentable>'
    end

    def truncate_bytes(str, max_bytes)
      return str if str.bytesize <= max_bytes
      return str[0, max_bytes] if str.ascii_only?
      return str.byteslice(0, max_bytes) unless str.valid_encoding?

      len = max_bytes
      while len > 0
        slice = str.byteslice(0, len)
        return slice if slice.valid_encoding?

        len -= 1
      end
      ''
    end

    # The methods that change the scope never raise into the application, also when a name, key or
    # message cannot be made a String.
    def scope_change_failed(error)
      Monitorio.log_internal(:warn, "Monitorio could not change the scope: #{error}")
      nil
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
