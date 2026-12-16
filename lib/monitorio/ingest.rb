# frozen_string_literal: true

require 'json'
require 'stringio'
require 'uri'
require 'zlib'

module Monitorio
  module Ingest
    SDK_NAME = 'monitorio-ruby'
    MAX_QUEUE_SIZE = 1000
    MAX_RETRY_AFTER = 60.0
    ATEXIT_FLUSH_TIMEOUT = 2.0
    # 200 KB of event JSON. The server puts an event in one 240 KiB queue message. It drops an event that
    # does not fit and still answers HTTP 200.
    MAX_EVENT_BYTES = 200_000
    TRIMMED_FRAMES = 20
    EVENT_CONTENT_TYPE = 'application/json'
    # The SDK uses the status and the headers of an answer to an envelope or a ping, not the body.
    MAX_INSPECT_DEPTH = 100
    MAX_INSPECT_NODES = 10_000
    MAX_RESPONSE_BYTES = 16 * 1024

    class ResponseTooLarge < StandardError; end
    StatusResponse = Struct.new(:code, :headers)

    @start_lock = Mutex.new
    @atexit_registered = false

    class << self
      # The scheme, host, port and path prefix that pings and envelopes are sent to, or nil when
      # the ingest URL is not an http(s) URL.
      def base_url(ingest_url = nil)
        raw = ingest_url.nil? ? Monitorio.ingest_url : ingest_url
        raw = DEFAULT_INGEST_URL if raw.nil? || (raw.is_a?(String) && raw.strip.empty?)
        return nil unless raw.is_a?(String)

        raw = raw.strip
        raw = "https://#{raw}" unless raw.include?('://')
        parsed = URI.parse(raw)
        return nil unless %w[http https].include?(parsed.scheme) && parsed.host && !parsed.host.empty?

        host = parsed.host
        host = "[#{host}]" if host.include?(':') && !host.start_with?('[')
        explicit_port = parsed.port && parsed.port != parsed.default_port
        netloc = explicit_port ? "#{host}:#{parsed.port}" : host
        path = parsed.path.to_s.sub(%r{\A/+}, '').sub(%r{/+\z}, '')
        prefix = path.empty? ? '' : "/#{path}"
        "#{parsed.scheme}://#{netloc}#{prefix}"
      rescue URI::InvalidURIError, ArgumentError
        nil
      end

      def credentials_from_key(key, ingest_url = nil)
        return nil unless key.is_a?(String)

        ingest_key = key.strip
        return nil if ingest_key.empty?

        base = base_url(ingest_url)
        return nil if base.nil?

        [ingest_key, "#{base}/e", "#{base.sub('://', "://#{ingest_key}@")}/1"]
      end

      def sdk_info
        { 'name' => SDK_NAME, 'version' => Monitorio::VERSION }
      end

      def auth_header(ingest_key)
        "Sentry sentry_key=#{ingest_key}, sentry_version=7, sentry_client=#{SDK_NAME}/#{Monitorio::VERSION}"
      end

      def request_headers(ingest_key)
        {
          'Content-Type' => 'application/x-sentry-envelope',
          'Content-Encoding' => 'gzip',
          'User-Agent' => Monitorio::USER_AGENT,
          'X-Sentry-Auth' => auth_header(ingest_key)
        }
      end

      def format_timestamp(value = nil)
        (value || Time.now).utc.strftime('%Y-%m-%dT%H:%M:%S.%6NZ')
      end

      def json_bytes(obj)
        text = JSON.generate(json_safe(obj))
        text.encode('UTF-8', invalid: :replace, undef: :replace, replace: '?').b
      end

      def serialize_envelope(headers, items)
        parts = [json_bytes(headers), "\n".b]
        items.each do |item_headers, payload|
          payload_bytes = payload.b
          merged = item_headers.merge('length' => payload_bytes.bytesize)
          parts << json_bytes(merged) << "\n".b << payload_bytes << "\n".b
        end
        parts.join
      end

      def gzip_bytes(data)
        io = StringIO.new(''.b)
        gz = Zlib::GzipWriter.new(io, 6)
        gz.write(data)
        gz.close
        io.string
      end

      # The event as JSON, trimmed to MAX_EVENT_BYTES. Returns nil when the event is over the limit
      # after every trim: the server would drop it.
      def event_bytes(event)
        payload = json_bytes(event)
        return payload if payload.bytesize <= MAX_EVENT_BYTES

        begin
          copy = event.dup
          dropped = []
          event_trims.each do |note, trim_fn|
            next unless trim_fn.call(copy)

            dropped << note
            extra = copy['extra'].is_a?(Hash) ? copy['extra'].dup : {}
            extra['_trimmed'] = "#{dropped.join('; ')}: event over #{MAX_EVENT_BYTES / 1000} KB"
            copy['extra'] = extra
            payload = json_bytes(copy)
            return payload if payload.bytesize <= MAX_EVENT_BYTES
          end
        rescue StandardError => e
          Monitorio.log_internal(:warn, "Monitorio could not trim an oversized event: #{e}")
        end
        nil
      end

      def event_envelope(payload, event_id, sent_at: nil, dsn: nil)
        headers = {
          'event_id' => event_id,
          'sent_at' => format_timestamp(sent_at),
          'sdk' => sdk_info
        }
        headers['dsn'] = dsn if dsn && !dsn.empty?
        item = { 'type' => 'event', 'content_type' => EVENT_CONTENT_TYPE }
        serialize_envelope(headers, [[item, payload]])
      end

      # Sends a request and reads at most MAX_RESPONSE_BYTES of the answer body (counted after gzip is
      # inflated). A longer body is not read: the connection is closed, and the caller gets the status
      # and the headers.
      def bounded_request(method, url, options)
        read = 0
        http_response = nil
        HTTParty.public_send(method, url, options.merge(stream_body: true)) do |fragment|
          http_response = fragment.http_response if fragment.respond_to?(:http_response)
          read += fragment.bytesize
          raise ResponseTooLarge if read > MAX_RESPONSE_BYTES
        end
      rescue ResponseTooLarge
        status_response(http_response)
      end

      def get_transport
        @transport ||= Transport.new
      end

      def set_transport(transport)
        previous = get_transport
        @transport = transport
        previous
      end

      def submit_event(event)
        get_transport.submit_event(event)
      end

      def flush(timeout: 2.0)
        return true if @transport.nil?

        get_transport.flush(timeout: timeout)
      rescue StandardError => e
        Monitorio.log_internal(:warn, "Monitorio flush failed: #{e}")
        false
      end

      attr_reader :start_lock

      def register_atexit
        return if @atexit_registered

        @atexit_registered = true
        at_exit { flush(timeout: ATEXIT_FLUSH_TIMEOUT) }
      end

      private

      def status_response(http_response)
        return nil if http_response.nil?

        headers = {}
        http_response.each_header { |name, value| headers[name] = value }
        StatusResponse.new(http_response.code.to_i, headers)
      end

      def json_safe(value, depth = 0, seen = {}.compare_by_identity)
        case value
        when Float
          value.finite? ? value : value.to_s
        when String
          scrub_utf8(value)
        when Integer, TrueClass, FalseClass, NilClass
          value
        when Hash
          return safe_inspect(value) if depth >= 25 || seen[value]

          next_seen = seen.dup
          next_seen[value] = true
          result = {}
          value.each do |k, v|
            result[scrub_utf8(k.to_s)] = json_safe(v, depth + 1, next_seen)
          end
          result
        when Array
          return safe_inspect(value) if depth >= 25 || seen[value]

          next_seen = seen.dup
          next_seen[value] = true
          value.map { |item| json_safe(item, depth + 1, next_seen) }
        else
          scrub_utf8(safe_inspect(value))
        end
      end

      def scrub_utf8(str)
        str.encode('UTF-8', invalid: :replace, undef: :replace, replace: '?')
      rescue StandardError
        str.to_s.b.encode('UTF-8', 'BINARY', invalid: :replace, undef: :replace, replace: '?')
      end

      # inspect of a very deep Array or Hash overflows the stack. Most Ruby versions then raise
      # SystemStackError, which is not a StandardError. Ruby 2.7 and 3.0 end the process with an error
      # that no rescue catches, so the depth is looked at first.
      def safe_inspect(value)
        return value.to_s if value.is_a?(Symbol)
        return "<unrepresentable #{value.class.name}>" if too_deep?(value)

        value.inspect
      rescue StandardError, SystemStackError
        "<unrepresentable #{value.class.name}>"
      end

      # True for an Array or a Hash that is nested deeper than inspect can read, or that is too large
      # to look through. It walks the value with a list, not with recursion.
      def too_deep?(value)
        return false unless value.is_a?(Array) || value.is_a?(Hash)

        seen = {}.compare_by_identity
        pending = [[value, 1]]
        until pending.empty?
          item, depth = pending.pop
          next if seen[item]
          return true if depth > MAX_INSPECT_DEPTH || seen.size >= MAX_INSPECT_NODES

          seen[item] = true
          (item.is_a?(Hash) ? item.keys + item.values : item).each do |child|
            pending << [child, depth + 1] if child.is_a?(Array) || child.is_a?(Hash)
          end
        end
        false
      rescue StandardError
        true
      end

      # Capture and Scope use these as well.
      public :safe_inspect, :too_deep?

      def own_frames(event)
        exception = event['exception']
        return [] unless exception.is_a?(Hash)

        raw_values = exception['values']
        return [] unless raw_values.is_a?(Array)

        values = []
        frame_lists = []
        raw_values.each do |val|
          next unless val.is_a?(Hash)

          stacktrace = val['stacktrace']
          if stacktrace.is_a?(Hash) && stacktrace['frames'].is_a?(Array) && !stacktrace['frames'].empty?
            frames = stacktrace['frames'].map { |f| f.is_a?(Hash) ? f.dup : f }
            val_copy = val.merge('stacktrace' => stacktrace.merge('frames' => frames))
            values << val_copy
            frame_lists << frames
          else
            values << val
          end
        end
        event['exception'] = exception.merge('values' => values) unless values.empty?
        frame_lists
      end

      def drop_local_vars(event)
        dropped = false
        own_frames(event).each do |frames|
          frames.each do |frame|
            next unless frame.is_a?(Hash) && frame.key?('vars')

            frame.delete('vars')
            dropped = true
          end
        end
        dropped
      end

      def drop_breadcrumbs(event)
        return false unless event.key?('breadcrumbs')

        event.delete('breadcrumbs')
        true
      end

      def drop_source_context(event)
        dropped = false
        own_frames(event).each do |frames|
          frames.each do |frame|
            next unless frame.is_a?(Hash)

            %w[pre_context post_context].each do |key|
              if frame.key?(key)
                frame.delete(key)
                dropped = true
              end
            end
          end
        end
        dropped
      end

      def drop_extra(event)
        extra = event['extra']
        return false unless extra.is_a?(Hash)
        return false if extra.keys.all? { |k| k == '_trimmed' }

        event['extra'] = {}
        true
      end

      def keep_last_frames(event)
        cut = false
        own_frames(event).each do |frames|
          if frames.length > TRIMMED_FRAMES
            frames.slice!(0, frames.length - TRIMMED_FRAMES)
            cut = true
          end
        end
        cut
      end

      def drop_key(event, key)
        return false unless event.key?(key)

        event.delete(key)
        true
      end

      def event_trims
        [
          ['local variables dropped', method(:drop_local_vars)],
          ['breadcrumbs dropped', method(:drop_breadcrumbs)],
          ['source context dropped', method(:drop_source_context)],
          ['extra dropped', method(:drop_extra)],
          ["frames cut to the last #{TRIMMED_FRAMES} per exception", method(:keep_last_frames)],
          ['request dropped', ->(event) { drop_key(event, 'request') }],
          ['contexts dropped', ->(event) { drop_key(event, 'contexts') }]
        ]
      end
    end

    class FlushSignal
      def initialize
        @mutex = Mutex.new
        @cond = ConditionVariable.new
        @done = false
      end

      def signal
        @mutex.synchronize do
          @done = true
          @cond.broadcast
        end
      end

      def wait(timeout)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout.to_f
        @mutex.synchronize do
          until @done
            remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            return false if remaining <= 0

            @cond.wait(@mutex, remaining)
          end
          true
        end
      end
    end

    class Transport
      attr_reader :dropped

      def initialize(send: nil, maxsize: MAX_QUEUE_SIZE)
        @send = send || method(:http_send)
        @maxsize = maxsize
        @queue = nil
        @thread = nil
        @pid = nil
        @rate_limited_until = 0.0
        @reported_rate_limit = false
        @reported_missing_key = false
        @reported_invalid_key = false
        @reported_rejected_key = false
        @reported_send_failure = false
        @reported_oversized_event = false
        @dropped = 0
      end

      def submit_event(event)
        resolved = resolve_credentials
        return false if resolved.nil?

        ingest_key, url, public_dsn = resolved
        payload = Ingest.event_bytes(event)
        if payload.nil?
          report_oversized_event
          return false
        end

        enqueue([:event, url, ingest_key, public_dsn, event['event_id'], payload])
      end

      def flush(timeout: 2.0)
        return true if @thread.nil? || @pid != Process.pid || !@thread.alive?

        deadline = monotonic_now + timeout.to_f
        signal = FlushSignal.new
        return false unless enqueue_with_timeout([:flush, signal], deadline)

        remaining = [0.0, deadline - monotonic_now].max
        signal.wait(remaining)
      end

      private

      def monotonic_now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def resolve_credentials
        if Monitorio.ingest_key.nil? || Monitorio.ingest_key.to_s.strip.empty?
          unless @reported_missing_key
            @reported_missing_key = true
            Monitorio.log_internal(
              :error,
              'No ingest_key detected. Set Monitorio.ingest_key to capture exceptions and messages.'
            )
          end
          return nil
        end

        parsed = Ingest.credentials_from_key(Monitorio.ingest_key, Monitorio.ingest_url)
        if parsed.nil? && !@reported_invalid_key
          @reported_invalid_key = true
          Monitorio.log_internal(:error, 'Invalid Monitorio.ingest_key or Monitorio.ingest_url.')
        end
        parsed
      end

      def enqueue(item)
        ensure_worker
        @queue.push(item, true)
        true
      rescue ThreadError
        @dropped += 1
        if @dropped == 1 || (@dropped % 1000).zero?
          Monitorio.log_internal(:warn, "Monitorio ingest queue is full, #{@dropped} item(s) dropped so far.")
        end
        false
      rescue StandardError => e
        Monitorio.log_internal(:warn, "Monitorio could not queue an item: #{e}")
        false
      end

      def enqueue_with_timeout(item, deadline)
        loop do
          @queue.push(item, true)
          return true
        rescue ThreadError
          return false if monotonic_now >= deadline

          sleep(0.01)
        end
      end

      def ensure_worker
        pid = Process.pid
        return if @pid == pid && @thread && @thread.alive?

        Ingest.start_lock.synchronize do
          return if @pid == pid && @thread && @thread.alive?

          @queue = SizedQueue.new(@maxsize) if @pid != pid || @queue.nil?
          @rate_limited_until = 0.0 if @pid != pid

          queue = @queue
          @thread = Thread.new { run_worker(queue) }
          @pid = pid
        end
        Ingest.register_atexit
      end

      def run_worker(queue)
        loop do
          item = queue.pop
          begin
            case item[0]
            when :event
              _, url, ingest_key, public_dsn, event_id, payload = item
              envelope = Ingest.event_envelope(payload, event_id, dsn: public_dsn)
              deliver(url, ingest_key, envelope)
            when :flush
              item[1].signal
            end
          rescue StandardError => e
            Monitorio.log_internal(:warn, "Monitorio could not send an envelope: #{e}")
          end
        end
      end

      def deliver(url, ingest_key, body, count = 1)
        left = @rate_limited_until - monotonic_now
        if left.positive?
          @dropped += count
          unless @reported_rate_limit
            @reported_rate_limit = true
            Monitorio.log_internal(
              :warn,
              format('Monitorio is rate limited for %.0f more seconds; dropping envelopes until then.', left)
            )
          end
          return
        end

        begin
          headers = Ingest.request_headers(ingest_key)
          data = Ingest.gzip_bytes(body)
          response = Hosts.walk(url.delete_suffix('/e')) do |host|
            @send.call("#{host}/e", data, headers, Monitorio.ingest_timeout)
          end
        rescue StandardError => e
          report_send_failure("Monitorio could not send an envelope to #{url}: #{e}")
          return
        end

        status = response.respond_to?(:code) ? response.code : nil
        return unless status.is_a?(Integer)

        if status == 429
          delay = retry_after(response)
          @rate_limited_until = monotonic_now + delay
          @reported_rate_limit = false
          Monitorio.log_internal(
            :warn,
            format('Monitorio rate limited the envelope (HTTP 429); not sending for %.0f seconds.', delay)
          )
        elsif [401, 403].include?(status)
          unless @reported_rejected_key
            @reported_rejected_key = true
            Monitorio.log_internal(
              :error,
              "Monitorio rejected the ingest key (HTTP #{status}), " \
              'so events are not stored. Check Monitorio.ingest_key.'
            )
          end
        elsif status >= 300
          report_send_failure("Monitorio rejected an envelope with HTTP #{status}.")
        else
          @reported_send_failure = false
        end
      end

      def report_oversized_event
        @dropped += 1
        return if @reported_oversized_event

        @reported_oversized_event = true
        Monitorio.log_internal(
          :warn,
          "Monitorio did not send an event: it is over #{MAX_EVENT_BYTES / 1000} KB after trimming. " \
          'Further oversized events are not logged.'
        )
      end

      # Logs the first failed send; later failures are silent until a send succeeds.
      def report_send_failure(message)
        return if @reported_send_failure

        @reported_send_failure = true
        Monitorio.log_internal(:warn, "#{message} Further failures are not logged until an event is sent.")
      end

      def retry_after(response)
        headers = response.respond_to?(:headers) && response.headers ? response.headers : {}
        delay = nil
        limits = header_value(headers, 'X-Sentry-Rate-Limits')
        delay = parse_seconds(limits.split(',').first.to_s.split(':').first) if limits
        delay = parse_seconds(header_value(headers, 'Retry-After')) if delay.nil?
        delay = MAX_RETRY_AFTER if delay.nil?
        delay.clamp(0.0, MAX_RETRY_AFTER)
      end

      def header_value(headers, name)
        target = name.downcase
        headers.each do |k, v|
          return v.to_s if k.to_s.downcase == target
        end
        nil
      end

      def parse_seconds(value)
        return nil if value.nil?

        seconds = Float(value)
        seconds.finite? ? seconds : nil
      rescue ArgumentError, TypeError
        nil
      end

      def http_send(url, data, headers, timeout)
        Ingest.bounded_request(
          :post,
          url,
          body: data,
          headers: headers,
          timeout: timeout,
          format: :plain,
          follow_redirects: false
        )
      end
    end
  end
end
