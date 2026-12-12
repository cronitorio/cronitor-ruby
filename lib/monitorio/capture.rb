# frozen_string_literal: true

require 'English'
require 'etc'
require 'rbconfig'
require 'securerandom'
require 'socket'

module Monitorio
  module Capture
    MONITOR_TAG = 'cronitor.monitor'
    SERIES_TAG = 'cronitor.series'

    MAX_VALUE_LENGTH = 4000
    MAX_MESSAGE_LENGTH = 4000
    MAX_TAGS = 50
    MAX_TAG_KEY_LENGTH = 64
    MAX_TAG_VALUE_LENGTH = 400
    MAX_FINGERPRINT_PARTS = 32
    MAX_FINGERPRINT_LENGTH = 1024
    MAX_LABEL_LENGTH = 255
    MAX_CHAINED_EXCEPTIONS = 10
    MAX_FRAMES = 100
    MAX_LINE_LENGTH = 1000
    CONTEXT_LINES = 5
    SOURCE_CACHE_FILES = 100
    SOURCE_CACHE_MAX_FILE_BYTES = 512 * 1024

    EVENT_LEVELS = {
      'fatal' => 'fatal',
      'critical' => 'fatal',
      'error' => 'error',
      'warning' => 'warning',
      'warn' => 'warning',
      'info' => 'info',
      'debug' => 'debug'
    }.freeze

    BACKTRACE_RE = /\A(.+?):(\d+)(?::in [`'](.+)')?\z/.freeze
    MODULE_FUNCTION_RE = /\A([A-Z]\w*(?:::[A-Z]\w*)*)#(.+)\z/.freeze
    TEMPLATE_METHOD_RE =
      /\A(?:(?:rescue|ensure|block(?: \(\d+ levels\))?) in )*(?:[A-Z]\w*(?:::[A-Z]\w*)*#)?_[a-z0-9_]+_{2,3}\d+_\d+\z/i.freeze
    APP_DIRS_PATTERN = '(bin|exe|app|config|lib|test|spec)'
    VENDOR_DIR_PREFIX = "vendor#{File::SEPARATOR}"
    # Standard library, site_ruby, vendor_ruby and the default gem directory are all under this path.
    RUBY_LIBRARY_PREFIX = "#{RbConfig::CONFIG['rubylibprefix']}#{File::SEPARATOR}"

    THREAD_JOB_KEY = :monitorio_current_job

    JobContext = Struct.new(:monitor, :series, :env)

    @atexit_registered = false
    @release_cache_mutex = Mutex.new
    @release_cache_computed = false
    @release_cache_root = nil
    @release_cache_value = nil
    @exception_state_mutex = Mutex.new
    # Each entry maps an exception to itself. Ruby 2.5 and 2.6 cannot store true, nil or a number in a
    # WeakMap, and any other value object would be collected while the exception is still alive.
    @captured_exceptions = ObjectSpace::WeakMap.new
    @opted_out_exceptions = ObjectSpace::WeakMap.new
    @source_cache_mutex = Mutex.new
    @source_cache = {}

    class << self
      def current_job
        Thread.current[THREAD_JOB_KEY]
      end

      def bind_job(monitor, series, env)
        previous = Thread.current[THREAD_JOB_KEY]
        effective_series = if series.nil? && previous && previous.monitor == monitor
                             previous.series
                           else
                             series
                           end
        Thread.current[THREAD_JOB_KEY] = JobContext.new(monitor, effective_series, env)
        previous
      end

      def unbind_job(token)
        Thread.current[THREAD_JOB_KEY] = token
      end

      # True when an event for this exception object has been queued. A Rails wrapper exception
      # (ActionView::Template::Error) also counts as sent when the exception that it wraps was sent.
      def captured?(exception)
        return false if exception.nil?
        return true if marked_captured?(exception)

        wrapped = Monitorio.unwrap_rails_wrapper_exception(exception)
        !wrapped.equal?(exception) && marked_captured?(wrapped)
      rescue StandardError
        false
      end

      def opted_out?(exception)
        return false if exception.nil?

        with_mutex(@exception_state_mutex) { !@opted_out_exceptions[exception].nil? }
      rescue StandardError
        false
      end

      def mark_opted_out(exception)
        return nil if exception.nil?

        with_mutex(@exception_state_mutex) { @opted_out_exceptions[exception] = exception }
      rescue StandardError
        nil
      end

      def reset_release_cache!
        with_mutex(@release_cache_mutex) do
          @release_cache_computed = false
          @release_cache_root = nil
          @release_cache_value = nil
        end
      end

      def register_atexit
        return if @atexit_registered

        @atexit_registered = true
        at_exit do
          capture_atexit_exception($ERROR_INFO)
        end
      end

      def capture_atexit_exception(exc)
        return if exc.nil?
        return unless Monitorio.capture_exceptions
        return unless Monitorio.ingest_key_configured?
        return if exc.is_a?(SystemExit) || exc.is_a?(SignalException)
        return if captured?(exc) || opted_out?(exc)

        _capture_exception(exc, level: 'fatal', mechanism: 'at_exit', handled: false)
        Ingest.flush(timeout: Ingest::ATEXIT_FLUSH_TIMEOUT)
      rescue StandardError => e
        Monitorio.log_internal(:warn, "Monitorio could not capture an uncaught exit exception: #{e}")
        nil
      end

      def capture_exception(exception = nil, monitor: nil, series: nil, level: 'error',
                            tags: nil, extra: nil, fingerprint: nil, user: nil, contexts: nil)
        _capture_exception(
          exception,
          monitor: monitor,
          series: series,
          level: level,
          tags: tags,
          extra: extra,
          fingerprint: fingerprint,
          user: user,
          contexts: contexts
        )
      end

      def capture_message(message, level: 'info', monitor: nil, series: nil,
                          tags: nil, extra: nil, fingerprint: nil, user: nil, contexts: nil)
        _capture_message(
          message,
          level: level,
          monitor: monitor,
          series: series,
          tags: tags,
          extra: extra,
          fingerprint: fingerprint,
          user: user,
          contexts: contexts
        )
      end

      def _capture_exception(exception, monitor: nil, series: nil, level: 'error', tags: nil, extra: nil,
                             fingerprint: nil, user: nil, contexts: nil, env: nil,
                             mechanism: 'generic', handled: true)
        exc = resolve_exception(exception)
        return nil if exc.nil?

        event = base_event(level, monitor, series, tags, extra, fingerprint, user, contexts, env)
        event['exception'] = { 'values' => exception_values(exc, mechanism, handled) }
        event_id = submit_event(event, { exception: exc })
        mark_chain_captured(exc) if event_id
        event_id
      rescue StandardError, SystemStackError => e
        Monitorio.log_internal(:warn, "Monitorio could not capture an exception: #{e}")
        nil
      end

      def _capture_message(message, level: 'info', monitor: nil, series: nil, tags: nil, extra: nil,
                           fingerprint: nil, user: nil, contexts: nil, env: nil)
        event = base_event(level, monitor, series, tags, extra, fingerprint, user, contexts, env)
        event['message'] = { 'formatted' => scrubbed_text(message, MAX_MESSAGE_LENGTH) }
        submit_event(event, {})
      rescue StandardError, SystemStackError => e
        Monitorio.log_internal(:warn, "Monitorio could not capture a message: #{e}")
        nil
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

      def submit_event(event, hint)
        event = apply_before_send(event, hint)
        return nil if event.nil?

        Ingest.submit_event(event) ? event['event_id'] : nil
      end

      # Runs Monitorio.before_send on a finished event. Returns the event to send, or nil when the hook
      # dropped it. A hook that fails also drops the event: an application removes data in this hook,
      # so the event must not leave without it.
      def apply_before_send(event, hint)
        hook = Monitorio.before_send
        return event if hook.nil?

        event_id = event['event_id']
        begin
          result = hook.call(event, hint)
        rescue StandardError, ScriptError, SystemStackError => e
          Monitorio.log_internal(:warn, "Monitorio before_send failed, the event was dropped: #{e.class}: #{e.message}")
          result = nil
        end

        if result.is_a?(Hash)
          result['event_id'] = event_id unless result.key?('event_id')
          return result
        end

        unless result.nil? || result == false
          Monitorio.log_internal(
            :warn,
            "Monitorio before_send returned #{result.class} instead of the event Hash or nil, the event was dropped."
          )
        end
        # The automatic hooks (Monitorio.job, at_exit) must not build the event of this exception again.
        mark_captured(hint[:exception])
        nil
      end

      def mark_captured(exception)
        return nil if exception.nil?

        with_mutex(@exception_state_mutex) { @captured_exceptions[exception] = exception }
      rescue StandardError
        nil
      end

      # The event holds the exception and its causes, so all of them count as sent. Rails raises a
      # wrapper (ActionView::Template::Error) first and hands over the unwrapped cause later; without
      # this the cause would be sent as a second event.
      def marked_captured?(exception)
        with_mutex(@exception_state_mutex) { !@captured_exceptions[exception].nil? }
      end

      def mark_chain_captured(exception)
        walk_chain(exception).each { |exc| mark_captured(exc) }
      end

      def resolve_exception(exception)
        exc = exception.nil? ? $ERROR_INFO : exception
        return nil if exc.nil?

        unless exc.is_a?(Exception)
          Monitorio.log_internal(:warn, "Monitorio capture_exception expects an Exception, got #{exc.class.name}")
          return nil
        end

        exc
      end

      def resolve_binding(monitor, series, env)
        job = current_job
        if job && (monitor.nil? || monitor == job.monitor)
          monitor = job.monitor
          series = job.series if series.nil?
          env = job.env if env.nil?
        end
        [monitor, series, resolve_event_environment(env)]
      end

      def resolve_event_environment(env)
        non_empty(env) ||
          non_empty(Monitorio.environment) ||
          rails_environment ||
          non_empty(ENV['RAILS_ENV']) ||
          non_empty(ENV['RACK_ENV'])
      end

      def rails_environment
        return nil unless defined?(::Rails) && ::Rails.respond_to?(:env)

        non_empty(::Rails.env)
      rescue StandardError
        nil
      end

      def resolve_event_release
        non_empty(Monitorio.release) ||
          non_empty(ENV['HEROKU_BUILD_COMMIT']) ||
          non_empty(ENV['HEROKU_SLUG_COMMIT']) ||
          non_empty(ENV['KAMAL_VERSION']) ||
          cached_file_release
      end

      def cached_file_release
        root = Monitorio.project_root
        with_mutex(@release_cache_mutex) do
          if @release_cache_computed && @release_cache_root == root
            return @release_cache_value
          end

          @release_cache_root = root
          @release_cache_value = detect_file_release(root)
          @release_cache_computed = true
          @release_cache_value
        end
      end

      def detect_file_release(root)
        return nil if root.nil? || root.empty?

        detect_capistrano_revision(root) || detect_git_head(root)
      rescue StandardError
        nil
      end

      def detect_capistrano_revision(root)
        path = File.join(root, 'REVISION')
        return nil unless File.file?(path) && File.readable?(path)

        non_empty(File.read(path).strip)
      rescue StandardError
        nil
      end

      def detect_git_head(root)
        git_entry = File.join(root, '.git')
        git_dir = resolve_git_dir(git_entry, root)
        return nil if git_dir.nil?

        head_path = File.join(git_dir, 'HEAD')
        return nil unless File.file?(head_path) && File.readable?(head_path)

        head = File.read(head_path).strip
        return nil if head.empty?

        if head.start_with?('ref:')
          ref = head.sub(/\Aref:\s*/, '').strip
          return nil if ref.empty? || ref.include?('..')

          resolve_git_ref(git_dir, ref)
        else
          head
        end
      rescue StandardError
        nil
      end

      def resolve_git_dir(git_entry, root)
        if File.directory?(git_entry)
          git_entry
        elsif File.file?(git_entry) && File.readable?(git_entry)
          match = /\Agitdir:\s*(.+)\z/.match(File.read(git_entry).strip)
          match ? File.expand_path(match[1], root) : nil
        end
      end

      def resolve_git_ref(git_dir, ref)
        search_dirs = [git_dir]
        commondir_path = File.join(git_dir, 'commondir')
        if File.file?(commondir_path) && File.readable?(commondir_path)
          common = File.read(commondir_path).strip
          search_dirs << File.expand_path(common, git_dir) unless common.empty?
        end

        search_dirs.uniq.each do |dir|
          loose = File.join(dir, ref)
          if File.file?(loose) && File.readable?(loose)
            sha = File.read(loose).strip
            return sha unless sha.empty?
          end

          packed = File.join(dir, 'packed-refs')
          next unless File.file?(packed) && File.readable?(packed)

          File.foreach(packed) do |line|
            stripped = line.strip
            next if stripped.empty? || stripped.start_with?('#', '^')

            sha, name = stripped.split(' ', 2)
            return sha if name == ref && sha && !sha.empty?
          end
        end
        nil
      end

      def non_empty(value)
        return nil if value.nil?

        str = safe_str(value)
        str.empty? ? nil : str
      end

      def base_event(level, monitor, series, tags, extra, fingerprint, user, contexts, env)
        global_snap = Scope.global.snapshot
        iso = Scope.isolated
        iso_snap = iso ? iso.snapshot : nil

        merged_tags = merge_tags(global_snap, iso_snap, tags)
        monitor = merged_tags[MONITOR_TAG] if monitor.nil?
        series = merged_tags[SERIES_TAG] if series.nil?
        monitor, series, env = resolve_binding(monitor, series, env)

        bound = {}
        bound[MONITOR_TAG] = monitor unless monitor.nil?
        bound[SERIES_TAG] = series unless series.nil?

        event_tags = {}
        (bound.to_a + merged_tags.to_a).each do |key, value|
          tag_key = truncate(safe_str(key), MAX_TAG_KEY_LENGTH)
          next if event_tags.key?(tag_key) || event_tags.length >= MAX_TAGS

          event_tags[tag_key] = if Filtering.sensitive_key?(tag_key)
                                  Filtering::FILTERED
                                else
                                  truncate(safe_str(value), MAX_TAG_VALUE_LENGTH)
                                end
        end

        event = {
          'event_id' => SecureRandom.hex(16),
          'timestamp' => Ingest.format_timestamp,
          'platform' => 'ruby',
          'level' => EVENT_LEVELS.fetch(safe_str(level).downcase, 'error'),
          'server_name' => truncate(hostname, MAX_LABEL_LENGTH),
          'tags' => event_tags,
          'contexts' => filter_each_context(merge_contexts(global_snap, iso_snap, contexts)),
          'extra' => filter_extra(merge_extra(global_snap, iso_snap, extra)),
          'sdk' => Ingest.sdk_info
        }

        merged_user = merge_user(global_snap, iso_snap, user)
        event['user'] = merged_user unless merged_user.empty?

        crumbs = iso_snap ? iso_snap[:breadcrumbs] : global_snap[:breadcrumbs]
        event['breadcrumbs'] = { 'values' => crumbs.map { |crumb| filter_breadcrumb(crumb) } } unless crumbs.empty?

        txn = resolve_scope_field(global_snap, iso_snap, :transaction, :transaction_set)
        event['transaction'] = truncate(safe_str(txn), MAX_LABEL_LENGTH) if txn && !txn.to_s.empty?

        req = resolve_scope_field(global_snap, iso_snap, :request, :request_set)
        event['request'] = req if req.is_a?(Hash) && !req.empty?

        unless fingerprint.nil?
          parts = fingerprint.is_a?(String) ? [fingerprint] : Array(fingerprint)
          event['fingerprint'] = parts.first(MAX_FINGERPRINT_PARTS).map do |part|
            truncate(safe_str(part), MAX_FINGERPRINT_LENGTH)
          end
        end

        release = resolve_event_release
        event['release'] = truncate(safe_str(release), MAX_LABEL_LENGTH) if release && !release.to_s.empty?
        event['environment'] = truncate(safe_str(env), MAX_LABEL_LENGTH) if env && !env.to_s.empty?
        event
      end

      # The values of sensitive keys in data that the application gave to the SDK do not leave the
      # machine. The name of a context is not checked, only the keys inside it.
      def filter_each_context(contexts)
        contexts.transform_values { |context| Filtering.filter_keys(context) }
      end

      def filter_extra(extra)
        filtered = Filtering.filter_keys(extra)
        filtered.is_a?(Hash) ? filtered : {}
      end

      def filter_breadcrumb(crumb)
        return crumb unless crumb.is_a?(Hash) && crumb['data'].is_a?(Hash)

        crumb.merge('data' => Filtering.filter_keys(crumb['data']))
      end

      def merge_tags(global_snap, iso_snap, call_tags)
        merged = {}
        global_snap[:tags].each { |k, v| merged[k.to_s] = v }
        iso_snap[:tags].each { |k, v| merged[k.to_s] = v } if iso_snap
        if call_tags.is_a?(Hash)
          call_tags.each do |k, v|
            next if k.nil?

            merged[k.to_s] = v
          end
        end
        merged
      end

      def merge_extra(global_snap, iso_snap, call_extra)
        merged = global_snap[:extra].dup
        merged.merge!(iso_snap[:extra]) if iso_snap
        if call_extra.is_a?(Hash)
          call_extra.each do |k, v|
            next if k.nil?

            merged[k.to_s] = v
          end
        end
        merged
      end

      def merge_user(global_snap, iso_snap, call_user)
        return stringify_hash_keys(call_user) if call_user.is_a?(Hash)

        if iso_snap
          iso_snap[:user_set] ? iso_snap[:user].dup : global_snap[:user].merge(iso_snap[:user])
        else
          global_snap[:user].dup
        end
      end

      def merge_contexts(global_snap, iso_snap, call_contexts)
        merged = default_contexts
        global_snap[:contexts].each { |k, v| merged[k] = v.is_a?(Hash) ? v.dup : v }
        if iso_snap
          iso_snap[:unset_contexts].each_key { |k| merged.delete(k) }
          iso_snap[:contexts].each { |k, v| merged[k] = v.is_a?(Hash) ? v.dup : v }
        end
        if call_contexts.is_a?(Hash)
          call_contexts.each do |k, v|
            next if k.nil?

            key = k.to_s
            if v.nil?
              merged.delete(key)
            elsif v.is_a?(Hash)
              merged[key] = stringify_hash_keys(v)
            end
          end
        end
        merged
      end

      def resolve_scope_field(global_snap, iso_snap, field, set_flag)
        return global_snap[field] unless iso_snap

        iso_snap[set_flag] ? iso_snap[field] : (iso_snap[field] || global_snap[field])
      end

      def stringify_hash_keys(hash)
        result = {}
        hash.each do |k, v|
          next if k.nil?

          result[k.to_s] = v
        end
        result
      end

      def default_contexts
        {
          'os' => os_context.dup,
          'runtime' => runtime_context.dup
        }
      end

      def os_context
        @os_context ||= begin
          ctx = {}
          begin
            uname = Etc.uname
            ctx['name'] = uname[:sysname] || RbConfig::CONFIG['host_os']
            ctx['version'] = uname[:release]
            ctx['kernel_version'] = uname[:version]
            ctx['machine'] = uname[:machine]
          rescue StandardError
            ctx['name'] = RbConfig::CONFIG['host_os']
            ctx['machine'] = RbConfig::CONFIG['host_cpu']
          end
          ctx.compact.freeze
        end
      end

      def runtime_context
        @runtime_context ||= {
          'name' => 'ruby',
          'version' => RUBY_DESCRIPTION
        }.freeze
      end

      def walk_chain(exception)
        chain = []
        seen = {}.compare_by_identity
        current = exception
        while current.is_a?(Exception) && !seen[current] && chain.length < MAX_CHAINED_EXCEPTIONS
          chain << current
          seen[current] = true
          current = current.respond_to?(:cause) ? current.cause : nil
        end
        chain.reverse
      end

      def exception_values(exception, mechanism, handled)
        seen_backtraces = []
        walk_chain(exception).map do |exc|
          type_name = exc.class.name || safe_str(exc.class)
          entry = {
            'type' => type_name,
            'value' => scrubbed_text(exc.message, MAX_VALUE_LENGTH),
            'module' => type_module(type_name),
            'mechanism' => { 'type' => mechanism, 'handled' => handled }
          }
          bt = exc.backtrace
          if bt.is_a?(Array) && !bt.empty?
            duplicate = seen_backtraces.any? { |prev| prev.equal?(bt) || prev == bt }
            unless duplicate
              seen_backtraces << bt
              frames = parse_frames(bt)
              vars = LocalVariables.for_exception(exc)
              frames.last['vars'] = vars if vars && !vars.empty? && !frames.empty?
              entry['stacktrace'] = { 'frames' => frames }
            end
          end
          entry
        end
      end

      def type_module(type_name)
        return nil unless type_name.include?('::')

        idx = type_name.rindex('::')
        type_name[0...idx]
      end

      def parse_frames(backtrace)
        return [] unless backtrace.is_a?(Array) && !backtrace.empty?

        entries = backtrace.reverse.reject { |line| job_wrapper_frame?(line) }
        if entries.length > MAX_FRAMES
          half = MAX_FRAMES / 2
          entries = entries[0, half] + entries[-half, half]
        end
        entries.map { |line| parse_frame(line) }
      end

      # The frame of Monitorio.job itself, which sits between the caller and the block in every job backtrace.
      def job_wrapper_frame?(line)
        match = BACKTRACE_RE.match(safe_str(line))
        !match.nil? && match[1] == Monitorio::JOB_SOURCE_FILE && /(\A|\.)job\z/.match?(match[3].to_s)
      end

      def parse_frame(line)
        str = safe_str(line)
        match = BACKTRACE_RE.match(str)
        if match
          raw_path = match[1]
          lineno = match[2].to_i
          label = match[3]
        else
          raw_path = str
          lineno = nil
          label = '<unknown>'
        end

        module_name, function = label.nil? ? [nil, nil] : split_label(label)
        abs_path = resolve_abs_path(raw_path)
        in_app = in_app?(raw_path, abs_path)
        filename = compute_filename(raw_path, abs_path, in_app)
        pre_context, context_line, post_context = source_context(abs_path, lineno)

        frame = {
          'filename' => filename,
          'abs_path' => abs_path,
          'lineno' => lineno,
          'context_line' => context_line,
          'pre_context' => pre_context,
          'post_context' => post_context,
          'in_app' => in_app
        }
        frame['module'] = module_name unless module_name.nil?
        frame['function'] = function unless function.nil?
        frame
      end

      def split_label(label)
        return [nil, nil] if TEMPLATE_METHOD_RE.match?(label)

        mod_match = MODULE_FUNCTION_RE.match(label)
        if mod_match
          [mod_match[1], mod_match[2]]
        else
          [nil, label]
        end
      end

      def resolve_abs_path(raw_path)
        return raw_path if raw_path.start_with?('<', '(')
        return expand_path(raw_path) if absolute_path?(raw_path)

        root = Monitorio.project_root
        if root && !root.empty?
          candidate = expand_path_in(raw_path, root)
          return candidate if candidate && File.file?(candidate)
        end

        candidate = expand_path_in(raw_path, nil)
        return candidate if candidate && File.file?(candidate)

        raw_path
      rescue StandardError
        raw_path
      end

      def absolute_path?(path)
        path.start_with?(File::SEPARATOR) || /\A[A-Za-z]:[\/\\]/.match?(path)
      end

      def expand_path(path)
        File.expand_path(path)
      rescue StandardError
        path
      end

      def expand_path_in(path, base_dir)
        base_dir ? File.expand_path(path, base_dir) : File.expand_path(path)
      rescue StandardError
        nil
      end

      def source_context(abs_path, lineno)
        return [[], nil, []] if lineno.nil? || lineno < 1 || abs_path.start_with?('<', '(')

        lines = source_lines(abs_path)
        return [[], nil, []] if lines.nil? || lines.empty? || lineno > lines.length

        index = lineno - 1
        start_idx = [0, index - CONTEXT_LINES].max
        end_idx = [lines.length - 1, index + CONTEXT_LINES].min
        window = lines[start_idx..end_idx].map do |l|
          truncate(l.chomp, MAX_LINE_LENGTH)
        end
        offset = index - start_idx
        pre = offset.positive? ? window[0...offset] : []
        post = (offset + 1) < window.length ? window[(offset + 1)..-1] : []
        [pre, window[offset], post]
      rescue StandardError
        [[], nil, []]
      end

      # A frame is in-app when its file is under project_root and is not vendored code, a gem or a
      # file of the Ruby installation. A relative path that names no file under project_root is
      # in-app only when it starts with one of the usual application directories.
      # The lines of a source file. A stack trace names the same few files again and again, so the
      # lines are kept per file until the file changes. The cache holds at most SOURCE_CACHE_FILES
      # files; a larger file is read each time.
      def source_lines(abs_path)
        stat = File.stat(abs_path)
        return nil unless stat.file? && stat.readable?

        version = [stat.mtime, stat.size]
        cached = with_mutex(@source_cache_mutex) { @source_cache[abs_path] }
        return cached[1] if cached && cached[0] == version

        lines = File.readlines(abs_path)
        if stat.size <= SOURCE_CACHE_MAX_FILE_BYTES
          with_mutex(@source_cache_mutex) do
            @source_cache.clear if @source_cache.size >= SOURCE_CACHE_FILES && !@source_cache.key?(abs_path)
            @source_cache[abs_path] = [version, lines]
          end
        end
        lines
      rescue SystemCallError, IOError
        nil
      end

      def in_app?(raw_path, abs_path)
        return false if gem_or_bundler_path?(raw_path) || gem_or_bundler_path?(abs_path)
        return false if abs_path.start_with?(RUBY_LIBRARY_PREFIX)

        root = Monitorio.project_root
        if root && !root.empty?
          prefix = ensure_trailing_separator(root)
          return !abs_path[prefix.length..-1].start_with?(VENDOR_DIR_PREFIX) if abs_path.start_with?(prefix)
        end

        pattern = in_app_pattern
        pattern.match?(raw_path) || pattern.match?(abs_path)
      end

      def gem_or_bundler_path?(path)
        target = path_for_gem_check(path)
        target.start_with?('gems/', 'bundler/') || target.include?('/gems/') || target.include?('/bundler/')
      end

      def path_for_gem_check(path)
        root = Monitorio.project_root
        if root && !root.empty?
          prefix = ensure_trailing_separator(root)
          return path[prefix.length..-1] if path.start_with?(prefix)
        end
        path
      end

      def in_app_pattern
        root = Monitorio.project_root
        if @in_app_pattern_root == root && @in_app_pattern
          return @in_app_pattern
        end

        @in_app_pattern_root = root
        @in_app_pattern = if root && !root.empty?
                            Regexp.new("\\A(#{Regexp.escape(root)}/)?#{APP_DIRS_PATTERN}")
                          else
                            Regexp.new("\\A#{APP_DIRS_PATTERN}")
                          end
      end

      def compute_filename(raw_path, abs_path, in_app)
        root = Monitorio.project_root
        root_prefix = root && !root.empty? ? ensure_trailing_separator(root) : nil
        under_root = !root_prefix.nil? && abs_path.start_with?(root_prefix)

        if under_root && in_app
          return abs_path[root_prefix.length..-1]
        end

        lp_prefix = longest_load_path_prefix(abs_path)
        return abs_path[lp_prefix.length..-1] if lp_prefix
        return abs_path[root_prefix.length..-1] if under_root

        raw_path
      end

      def longest_load_path_prefix(abs_path)
        best = nil
        $LOAD_PATH.each do |entry|
          str = entry.to_s
          next if str.empty?

          prefix = ensure_trailing_separator(str)
          next unless abs_path.start_with?(prefix)

          best = prefix if best.nil? || prefix.length > best.length
        end
        best
      end

      def ensure_trailing_separator(path)
        path.end_with?(File::SEPARATOR) ? path : "#{path}#{File::SEPARATOR}"
      end

      def hostname
        Socket.gethostname
      rescue StandardError
        ''
      end

      def truncate(value, length)
        value.length <= length ? value : value[0, length]
      end

      # The text of an exception or a message without the secrets that the log line scrubber removes.
      # The scrubber reads a little past the limit, so it also removes a secret that starts before
      # the limit and ends after it, and its cost does not grow with the size of the text.
      def scrubbed_text(value, max_length)
        text = safe_str(value)
        bound = max_length + Breadcrumbs::SCRUB_MARGIN_BYTES
        text = text[0, bound] if text.length > bound
        truncate(Filtering.scrub_text(text), max_length)
      end

      def safe_str(value)
        return value if value.is_a?(String)
        return "<unrepresentable #{value.class.name}>" if Ingest.too_deep?(value)

        value.to_s
      rescue StandardError, SystemStackError
        Ingest.safe_inspect(value)
      end
    end
  end
end
