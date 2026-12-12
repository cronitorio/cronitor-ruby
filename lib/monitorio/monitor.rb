# frozen_string_literal: true

module Monitorio
  class Monitor
    attr_reader :key, :api_key, :api_version, :env

    PING_RETRY_THRESHOLD = 3
    MONITOR_API_URL = 'https://monitor.io/api/monitors'

    module Formats
      ALL = [
        JSON = 'json',
        YAML = 'yaml'
      ].freeze
    end

    module Headers
      JSON = {
        'Content-Type': 'application/json',
        'User-Agent': "monitorio-ruby-#{Monitorio::VERSION}",
        'Cronitor-Version': Monitorio.api_version
      }.freeze
      YAML = JSON.merge({
                          'Content-Type': 'application/yaml'
                        })
    end

    def self.put(opts = {})
      rollback = opts[:rollback] || false
      opts.delete(:rollback)

      monitors = opts[:monitors] || [opts]
      url = MONITOR_API_URL
      if opts[:format] == Monitorio::Monitor::Formats::YAML
        url = "#{url}.yaml"
        monitors['rollback'] = true if rollback
        body = YAML.dump(monitors)
        headers = Monitorio::Monitor::Headers::YAML
      else
        body = {
          monitors: monitors,
          rollback: rollback
        }.to_json
        headers = Monitorio::Monitor::Headers::JSON
      end

      resp = HTTParty.put(
        url,
        basic_auth: {
          username: Monitorio.api_key,
          password: ''
        },
        body: body,
        headers: headers,
        timeout: opts[:timeout] || Monitorio.timeout
      )

      case resp.code
      when 200
        if opts[:format] == Monitorio::Monitor::Formats::YAML
          YAML.safe_load(resp.body)
        else
          out = []
          data = JSON.parse(resp.body)

          (data['monitors'] || []).each do |md|
            m = Monitor.new(md['key'])
            m.data = Monitorio.symbolize_keys(md)
            out << m
          end
          out.length == 1 ? out[0] : out
        end
      when 400
        raise ValidationError.new(resp.body)
      else
        raise Error.new("Error connecting to Monitorio: #{resp.code}\n #{resp.body}")
      end
    end

    def self.as_yaml(api_key: nil, api_version: nil)
      timeout = Monitorio.timeout || 10
      api_key = api_key || Monitorio.api_key

      unless api_key
        raise Error.new('No API key detected. Set Monitorio.api_key or pass api_key parameter')
      end

      headers = Monitorio::Monitor::Headers::YAML.dup
      headers[:'Cronitor-Version'] = api_version if api_version

      resp = HTTParty.get(
        "#{MONITOR_API_URL}.yaml",
        basic_auth: {
          username: api_key,
          password: ''
        },
        headers: headers,
        timeout: timeout
      )

      case resp.code
      when 200
        resp.body
      else
        raise Error.new("Unexpected error #{resp.code}: #{resp.body}")
      end
    end

    def delete
      resp = HTTParty.delete(
        "#{monitor_api_url}/#{key}",
        timeout: Monitorio.timeout,
        basic_auth: {
          username: api_key,
          password: ''
        },
        headers: Monitorio::Monitor::Headers::JSON
      )
      if resp.code != 204
        Monitorio.log_internal(:error, "Error deleting monitor: #{key}")
        return false
      end
      true
    end

    def initialize(key, api_key: nil, env: nil)
      @key = key
      @api_key = api_key || Monitorio.api_key
      @env = env || Monitorio.environment
    end

    # The API key is a credential, so inspect and pp show a placeholder for it. They do not show the data.
    def inspect
      "#<#{self.class.name} key=#{key.inspect} env=#{env.inspect} api_key=#{api_key.nil? ? 'nil' : '[Filtered]'}>"
    end

    def data
      return @data if defined?(@data)

      @data = fetch
      @data
    end

    def data=(data)
      @data = Monitorio.symbolize_keys(data)
    end

    def ping(params = {})
      retry_count = params[:retry_count] || 0
      if ping_key.nil?
        Monitorio.log_internal(
          :error,
          'No API key or ingest key detected. Set Monitorio.api_key or Monitorio.ingest_key, ' \
          'or initialize Monitor with an api_key:'
        )
        return false
      end
      base_url = Ingest.base_url
      if base_url.nil?
        Monitorio.log_internal(:error, "Invalid Monitorio.ingest_url. Expected a URL such as #{DEFAULT_INGEST_URL}.")
        return false
      end

      begin
        options = {
          query: clean_params(params),
          timeout: Monitorio.ingest_timeout,
          headers: Monitorio::Monitor::Headers::JSON,
          query_string_normalizer: lambda do |query|
            query.compact!
            metrics = query[:metric]
            query.delete(:metric)
            out = query.map { |k, v| "#{k}=#{v}" }
            out += metrics.map { |m| "metric=#{m}" } unless metrics.nil?
            out.join('&')
          end
          # query_string_normalizer for metrics. instead of metric[]=foo:1 we want metric=foo:1
        }
        # Net::HTTP sends a GET a second time when the connection drops or times out before a response.
        options[:max_retries] = 0 if Hosts.several?(base_url)
        response = Hosts.walk(base_url) { |host| Ingest.bounded_request(:get, ping_api_url(host), options) }

        if response.code != 200
          Monitorio.log_internal(:error, "Monitorio Telemetry Error: #{response.code}")
          return false
        end
        true
      rescue StandardError => e
        # rescue instances of StandardError i.e. Timeout::Error, SocketError, etc
        Monitorio.log_internal(:error, "Monitorio Telemetry Error: #{e}")
        return false if retry_count >= Monitor::PING_RETRY_THRESHOLD || Hosts.exhausted?(base_url, e)

        # apply a backoff before sending the next ping
        sleep(retry_count * 1.5 * rand)
        ping(params.merge(retry_count: retry_count + 1))
      end
    end

    def ok
      ping(state: 'ok')
    end

    def capture_exception(exception = nil, series: nil, level: 'error', tags: nil, extra: nil,
                          fingerprint: nil, user: nil, contexts: nil)
      Capture._capture_exception(
        exception,
        monitor: key,
        series: series,
        level: level,
        tags: tags,
        extra: extra,
        fingerprint: fingerprint,
        user: user,
        contexts: contexts,
        env: env
      )
    rescue StandardError => e
      Monitorio.log_internal(:warn, "Monitorio could not capture an exception: #{e}")
      nil
    end

    def capture_message(message, level: 'info', series: nil, tags: nil, extra: nil,
                        fingerprint: nil, user: nil, contexts: nil)
      Capture._capture_message(
        message,
        level: level,
        monitor: key,
        series: series,
        tags: tags,
        extra: extra,
        fingerprint: fingerprint,
        user: user,
        contexts: contexts,
        env: env
      )
    rescue StandardError => e
      Monitorio.log_internal(:warn, "Monitorio could not capture a message: #{e}")
      nil
    end

    def pause(hours = nil)
      pause_url = "#{monitor_api_url}/#{key}/pause"
      pause_url += "/#{hours}" unless hours.nil?

      resp = HTTParty.get(
        pause_url,
        timeout: Monitorio.timeout,
        headers: Monitorio::Monitor::Headers::JSON,
        basic_auth: {
          username: api_key,
          password: ''
        }
      )
      puts(resp.code)
      resp.code == 200
    end

    def unpause
      pause(0)
    end

    # The key in the ping URL: the API key, or the ingest key when there is no API key. nil with neither.
    def ping_key
      [api_key, Monitorio.ingest_key].map { |value| value.to_s.strip }.find { |value| !value.empty? }
    end

    def ping_api_url(base_url = Ingest.base_url)
      "#{base_url}/p/#{ping_key}/#{key}"
    end

    # @deprecated The SDK does not call this. The hosts that pings go to are in Monitorio::Hosts.
    def fallback_ping_api_url
      "https://cronitor.io/p/#{api_key}/#{key}"
    end

    def monitor_api_url
      MONITOR_API_URL
    end

    private

    def fetch
      unless api_key
        Monitorio.log_internal(
          :error,
          'No API key detected. Set Monitorio.api_key or initialize Monitor with the api_key kwarg'
        )
        return
      end

      HTTParty.get(
        monitor_api_url,
        basic_auth: {
          username: api_key,
          password: ''
        },
        timeout: Monitorio.timeout,
        headers: Monitorio::Monitor::Headers::JSON,
        format: :json
      )
    end

    def clean_params(params)
      {
        state: params.fetch(:state, nil),
        message: params.fetch(:message, nil),
        series: params.fetch(:series, nil),
        host: params.fetch(:host, Socket.gethostname),
        metric: params[:metrics]&.map { |k, v| "#{k}:#{v}" },
        stamp: Time.now.to_f,
        env: params.fetch(:env, env)
      }
    end
  end

  def self.symbolize_keys(obj)
    obj.inject({}) do |memo, (k, v)|
      memo[k.to_sym] = v
      memo
    end
  end
end
