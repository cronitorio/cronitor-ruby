# frozen_string_literal: true

require 'spec_helper'
require 'webmock/rspec'
require 'zlib'
require 'stringio'
require 'open3'
require 'rbconfig'

RSpec.describe 'Monitorio Error Tracking' do
  let(:test_ingest_key) { 'ing_test123' }
  let(:envelope_url) { 'https://ingest.monitor.io/e' }
  let(:test_api_key) { 'rest_api_key_123' }

  around do |example|
    saved = {
      api_key: Monitorio.api_key,
      api_version: Monitorio.api_version,
      environment: Monitorio.environment,
      ingest_key: Monitorio.ingest_key,
      ingest_url: Monitorio.ingest_url,
      ingest_timeout: Monitorio.ingest_timeout,
      timeout: Monitorio.timeout,
      release: Monitorio.release,
      capture_exceptions: Monitorio.capture_exceptions,
      logger: Monitorio.logger,
      config: Monitorio.config
    }
    previous_transport = Monitorio::Ingest.set_transport(Monitorio::Ingest::Transport.new)
    Monitorio.logger = Logger.new(StringIO.new)
    Monitorio.ingest_key = nil
    Monitorio.ingest_url = 'https://ingest.monitor.io'
    Monitorio.release = nil
    Monitorio.environment = nil
    Monitorio.capture_exceptions = true
    Monitorio.api_key = test_api_key
    Monitorio.api_version = nil

    example.run
  ensure
    Monitorio.flush(timeout: 1.0)
    Monitorio::Ingest.set_transport(previous_transport)
    saved.each { |k, v| Monitorio.public_send("#{k}=", v) }
    WebMock.reset!
  end

  def decode_envelope(gzipped_body)
    raw = Zlib::GzipReader.new(StringIO.new(gzipped_body)).read
    lines = raw.split("\n")
    {
      headers: JSON.parse(lines[0]),
      item_headers: JSON.parse(lines[1]),
      payload: JSON.parse(lines[2])
    }
  end

  describe 'environment configuration' do
    let(:env_probe_script) do
      <<~RUBY
        require 'monitorio'
        require 'json'
        print JSON.generate(
          api_key: Monitorio.api_key,
          api_version: Monitorio.api_version,
          environment: Monitorio.environment,
          timeout: Monitorio.timeout,
          ingest_timeout: Monitorio.ingest_timeout,
          config: Monitorio.config,
          auto_discover_sidekiq: Monitorio.auto_discover_sidekiq,
          ingest_key: Monitorio.ingest_key,
          ingest_url: Monitorio.ingest_url,
          release: Monitorio.release
        )
      RUBY
    end

    it 'reads the ingest key from MONITORIO_INGEST_KEY' do
      lib = File.expand_path('../lib', __dir__)
      out, status = Open3.capture2e(
        { 'MONITORIO_INGEST_KEY' => '0123456789abcdef0123456789abcdef', 'CRONITOR_INGEST_KEY' => nil },
        RbConfig.ruby, '-I', lib, '-e', "require 'monitorio'; print Monitorio.ingest_key"
      )
      expect(status).to be_success, out
      expect(out).to eq('0123456789abcdef0123456789abcdef')
    end

    it 'reads MONITORIO_INGEST_TIMEOUT and warns once about CRONITOR_PING_TIMEOUT' do
      lib = File.expand_path('../lib', __dir__)
      out, status = Open3.capture2e(
        { 'CRONITOR_PING_TIMEOUT' => '9', 'MONITORIO_INGEST_TIMEOUT' => '7', 'CRONITOR_INGEST_TIMEOUT' => nil },
        RbConfig.ruby, '-I', lib, '-e', "require 'monitorio'; puts Monitorio.ingest_timeout"
      )
      expect(status).to be_success, out
      warnings = out.lines.grep(/CRONITOR_PING_TIMEOUT/)
      expect(warnings.length).to eq(1)
      expect(warnings.first).to include('WARN', 'MONITORIO_INGEST_TIMEOUT')
      expect(out.lines.last).to eq("7.0\n")
    end

    it 'warns once about CRONITOR_TELEMETRY_DOMAIN and does not use it' do
      lib = File.expand_path('../lib', __dir__)
      out, status = Open3.capture2e(
        { 'CRONITOR_TELEMETRY_DOMAIN' => 'eu.cronitor.link', 'MONITORIO_INGEST_URL' => nil, 'CRONITOR_INGEST_URL' => nil },
        RbConfig.ruby, '-I', lib, '-e',
        "require 'monitorio'; 2.times { puts Monitorio::Monitor.new('k', api_key: 'a').ping_api_url }"
      )
      expect(status).to be_success, out
      warnings = out.lines.grep(/CRONITOR_TELEMETRY_DOMAIN/)
      expect(warnings.length).to eq(1)
      expect(warnings.first).to include('WARN', 'MONITORIO_INGEST_URL', 'https://eu.ingest.monitor.io')
      expect(out.lines.last(2)).to eq(["https://ingest.monitor.io/p/a/k\n"] * 2)
    end

    it 'prefers MONITORIO_* environment variables over CRONITOR_* equivalents' do
      lib = File.expand_path('../lib', __dir__)
      env = {
        'MONITORIO_API_KEY' => 'mon_api', 'CRONITOR_API_KEY' => 'cro_api',
        'MONITORIO_API_VERSION' => '2026-01-01', 'CRONITOR_API_VERSION' => '2020-10-01',
        'MONITORIO_ENVIRONMENT' => 'mon_prod', 'CRONITOR_ENVIRONMENT' => 'cro_prod',
        'MONITORIO_TIMEOUT' => '15', 'CRONITOR_TIMEOUT' => '25',
        'MONITORIO_INGEST_TIMEOUT' => '8', 'CRONITOR_INGEST_TIMEOUT' => '12',
        'MONITORIO_CONFIG' => './spec/support/monitorio.yaml', 'CRONITOR_CONFIG' => './spec/support/bad_config.yaml',
        'MONITORIO_AUTO_DISCOVER_SIDEKIQ' => 'false', 'CRONITOR_AUTO_DISCOVER_SIDEKIQ' => 'true',
        'MONITORIO_INGEST_KEY' => 'mon_ing', 'CRONITOR_INGEST_KEY' => 'cro_ing',
        'MONITORIO_INGEST_URL' => 'https://eu.ingest.monitor.io', 'CRONITOR_INGEST_URL' => 'https://cronitor.link',
        'MONITORIO_RELEASE' => 'mon_rel', 'CRONITOR_RELEASE' => 'cro_rel'
      }
      out, status = Open3.capture2e(env, RbConfig.ruby, '-I', lib, '-e', env_probe_script)
      expect(status).to be_success, out
      expect(JSON.parse(out)).to eq(
        'api_key' => 'mon_api', 'api_version' => '2026-01-01', 'environment' => 'mon_prod',
        'timeout' => 15.0, 'ingest_timeout' => 8.0, 'config' => './spec/support/monitorio.yaml',
        'auto_discover_sidekiq' => false, 'ingest_key' => 'mon_ing',
        'ingest_url' => 'https://eu.ingest.monitor.io', 'release' => 'mon_rel'
      )
    end

    it 'falls back to CRONITOR_* environment variables when MONITORIO_* are unset or empty' do
      lib = File.expand_path('../lib', __dir__)
      env = {
        'MONITORIO_API_KEY' => '', 'CRONITOR_API_KEY' => 'cro_api',
        'MONITORIO_API_VERSION' => nil, 'CRONITOR_API_VERSION' => '2020-10-01',
        'MONITORIO_ENVIRONMENT' => nil, 'CRONITOR_ENVIRONMENT' => 'cro_prod',
        'MONITORIO_TIMEOUT' => nil, 'CRONITOR_TIMEOUT' => '25',
        'MONITORIO_INGEST_TIMEOUT' => nil, 'CRONITOR_INGEST_TIMEOUT' => '12',
        'MONITORIO_CONFIG' => nil, 'CRONITOR_CONFIG' => './spec/support/monitorio.yaml',
        'MONITORIO_AUTO_DISCOVER_SIDEKIQ' => nil, 'CRONITOR_AUTO_DISCOVER_SIDEKIQ' => 'false',
        'MONITORIO_INGEST_KEY' => '', 'CRONITOR_INGEST_KEY' => 'cro_ing',
        'MONITORIO_INGEST_URL' => nil, 'CRONITOR_INGEST_URL' => 'https://eu.cronitor.link',
        'MONITORIO_RELEASE' => nil, 'CRONITOR_RELEASE' => 'cro_rel'
      }
      out, status = Open3.capture2e(env, RbConfig.ruby, '-I', lib, '-e', env_probe_script)
      expect(status).to be_success, out
      expect(JSON.parse(out)).to eq(
        'api_key' => 'cro_api', 'api_version' => '2020-10-01', 'environment' => 'cro_prod',
        'timeout' => 25.0, 'ingest_timeout' => 12.0, 'config' => './spec/support/monitorio.yaml',
        'auto_discover_sidekiq' => false, 'ingest_key' => 'cro_ing',
        'ingest_url' => 'https://eu.cronitor.link', 'release' => 'cro_rel'
      )
    end
  end

  describe 'timeouts' do
    it 'has no ping_timeout setting' do
      expect(Monitorio).not_to respond_to(:ping_timeout=)
    end

    it 'uses ingest_timeout for pings and envelopes' do
      Monitorio.ingest_timeout = 2.5
      Monitorio.ingest_key = test_ingest_key
      envelope_timeout = nil
      Monitorio::Ingest.set_transport(
        Monitorio::Ingest::Transport.new(
          send: lambda do |_url, _data, _headers, timeout|
            envelope_timeout = timeout
            Struct.new(:code, :headers).new(200, {})
          end
        )
      )
      expect(HTTParty).to receive(:get)
        .with('https://ingest.monitor.io/p/key/nightly-import', hash_including(timeout: 2.5))
        .and_return(instance_double(HTTParty::Response, code: 200))

      Monitorio::Monitor.new('nightly-import', api_key: 'key').ping
      Monitorio.capture_message('timed')
      expect(Monitorio.flush(timeout: 2.0)).to be(true)
      expect(envelope_timeout).to eq(2.5)
    end

    it 'reads numbers given as strings and falls back to the default for a bad value' do
      Monitorio.ingest_timeout = '7.5'
      Monitorio.timeout = '20'
      expect([Monitorio.ingest_timeout, Monitorio.timeout]).to eq([7.5, 20])

      ['abc', '', nil, 0, -3, Float::NAN, Float::INFINITY, [5]].each do |bad|
        Monitorio.ingest_timeout = bad
        Monitorio.timeout = bad
        expect([Monitorio.ingest_timeout, Monitorio.timeout]).to eq([5, 10])
      end
    end
  end

  describe 'ingest key and URL' do
    it 'has no DSN setting' do
      expect(Monitorio).not_to respond_to(:dsn=)
      expect(Monitorio::Ingest).not_to respond_to(:parse_dsn)
    end

    it 'has no telemetry_domain setting' do
      expect(Monitorio).not_to respond_to(:telemetry_domain=)
    end

    it 'sends pings and envelopes to the ingest URL' do
      Monitorio.ingest_url = 'eu.cronitor.link'

      expect(Monitorio::Monitor.new('nightly-import', api_key: 'key').ping_api_url).to eq(
        'https://eu.cronitor.link/p/key/nightly-import'
      )
      expect(Monitorio::Ingest.credentials_from_key('ing_abc123')[1]).to eq('https://eu.cronitor.link/e')
    end

    it 'keeps a path prefix in the ping URL' do
      Monitorio.ingest_url = 'http://localhost:9100/proxy/'

      expect(Monitorio::Monitor.new('nightly-import', api_key: 'key').ping_api_url).to eq(
        'http://localhost:9100/proxy/p/key/nightly-import'
      )
    end

    it 'pings the default host when the ingest URL is empty' do
      [nil, '', '  '].each do |empty|
        Monitorio.ingest_url = empty
        expect(Monitorio::Monitor.new('nightly-import', api_key: 'key').ping_api_url).to eq(
          'https://ingest.monitor.io/p/key/nightly-import'
        )
      end
    end

    it 'does not ping when the ingest URL is invalid' do
      Monitorio.ingest_url = 'ftp://ingest.monitor.io'
      log = StringIO.new
      Monitorio.logger = Logger.new(log)

      expect(Monitorio::Monitor.new('nightly-import', api_key: 'key').ping).to be(false)
      expect(WebMock).not_to have_requested(:any, /.*/)
      expect(log.string).to include('Monitorio.ingest_url')
      expect(log.string).not_to include('/p/key')
    end

    it 'posts to /e on the default host' do
      expect(Monitorio::Ingest.credentials_from_key('ing_abc123')).to eq(
        ['ing_abc123', 'https://ingest.monitor.io/e', 'https://ing_abc123@ingest.monitor.io/1']
      )
    end

    it 'supports a custom host, port and path prefix' do
      expect(Monitorio::Ingest.credentials_from_key('dev_key', 'http://localhost:9100/proxy/')).to eq(
        ['dev_key', 'http://localhost:9100/proxy/e', 'http://dev_key@localhost:9100/proxy/1']
      )
    end

    it 'returns nil for an empty or non-string key' do
      [nil, '', '   ', 123].each do |bad|
        expect(Monitorio::Ingest.credentials_from_key(bad)).to be_nil
      end
    end
  end

  describe 'ingest hosts' do
    let(:monitor) { Monitorio::Monitor.new('nightly-import') }

    after { Monitorio::Hosts.instance_variable_set(:@answered, nil) }

    def stub_ping(host, key = test_api_key)
      stub_request(:get, "#{host}/p/#{key}/nightly-import")
        .with(query: hash_including('state' => 'run', 'metric' => 'count:1'))
    end

    def ping(target = monitor)
      target.ping(state: 'run', metrics: { count: 1 })
    end

    it 'pings with the ingest key when there is no API key, and with the API key when both are set' do
      Monitorio.ingest_key = ' ing_Key123 '
      with_api_key = stub_ping('https://ingest.monitor.io').to_return(status: 200)
      with_ingest_key = stub_ping('https://ingest.monitor.io', 'ing_Key123').to_return(status: 200)

      expect(ping).to be(true)
      expect(with_api_key).to have_been_requested.once
      expect(with_ingest_key).not_to have_been_requested

      Monitorio.api_key = nil
      expect(ping(Monitorio::Monitor.new('nightly-import'))).to be(true)
      expect(with_ingest_key).to have_been_requested.once
    end

    it 'sends a ping to the next host when a host does not answer, and stops at an HTTP response' do
      first = stub_ping('https://ingest.monitor.io').to_return(status: 500).then.to_raise(SocketError)
      second = stub_ping('https://cronitor.link').to_timeout
      third = stub_ping('https://monitor.io').to_return(status: 200)

      expect(ping).to be(false)
      expect(second).not_to have_been_requested

      expect(ping).to be(true)
      expect(first).to have_been_requested.twice
      expect(second).to have_been_requested.once
      expect(third).to have_been_requested.once
    end

    it 'starts the next ping at the host that answered, then tries the other hosts' do
      first = stub_ping('https://ingest.monitor.io').to_raise(SocketError).then.to_return(status: 200)
      second = stub_ping('https://cronitor.link').to_return(status: 200).then.to_raise(SocketError)

      2.times { expect(ping).to be(true) }

      expect(first).to have_been_requested.twice
      expect(second).to have_been_requested.twice
    end

    it 'does not remember a fallback host that answers a ping with 500' do
      first = stub_ping('https://ingest.monitor.io').to_raise(SocketError).then.to_return(status: 200)
      second = stub_ping('https://cronitor.link').to_return(status: 500)

      expect(ping).to be(false)
      expect(ping).to be(true)

      expect(first).to have_been_requested.twice
      expect(second).to have_been_requested.once
    end

    it 'clears a remembered fallback host when it answers with 4xx or 5xx' do
      first = stub_ping('https://ingest.monitor.io').to_raise(SocketError).then.to_return(status: 200)
      second = stub_ping('https://cronitor.link').to_return(status: 200).then.to_return(status: 500)

      expect(ping).to be(true)
      expect(ping).to be(false)
      expect(ping).to be(true)

      expect(first).to have_been_requested.twice
      expect(second).to have_been_requested.twice
    end

    %w[https://eu.ingest.monitor.io https://eu.cronitor.link].each do |ingest_url|
      it "sends pings to the EU hosts only when the ingest URL is #{ingest_url}" do
        Monitorio.ingest_url = ingest_url
        first = stub_ping('https://eu.ingest.monitor.io').to_raise(Errno::ECONNREFUSED)
        second = stub_ping('https://eu.cronitor.link').to_raise(Errno::ECONNREFUSED)

        expect(ping).to be(false)

        expect(first).to have_been_requested.once
        expect(second).to have_been_requested.once
        expect(WebMock).not_to have_requested(:any, %r{//(ingest\.monitor\.io|cronitor\.link|monitor\.io)/})
      end
    end

    it 'turns off the HTTP client retry of a ping when there are other hosts, and keeps it for a custom host' do
      ok = instance_double(HTTParty::Response, code: 200)
      expect(HTTParty).to receive(:get).with(/ingest\.monitor\.io/, hash_including(max_retries: 0)).and_return(ok)
      expect(HTTParty).to receive(:get).with(/ping\.example\.com/, hash_excluding(:max_retries)).and_return(ok)

      ping
      Monitorio.ingest_url = 'https://ping.example.com'
      ping
    end

    it 'sends pings to a custom ingest URL only' do
      Monitorio.ingest_url = 'https://ping.example.com'
      custom = stub_ping('https://ping.example.com').to_raise(SocketError)
      allow(monitor).to receive(:sleep)

      expect(ping).to be(false)

      expect(custom).to have_been_requested.times(4)
      expect(WebMock).not_to have_requested(:any, /monitor\.io|cronitor/)
    end

    it 'sends an error event through the same hosts as a ping' do
      Monitorio.ingest_key = test_ingest_key
      first = stub_request(:post, 'https://ingest.monitor.io/e').to_raise(SocketError)
      second = stub_request(:post, 'https://cronitor.link/e').to_timeout
      third = stub_request(:post, 'https://monitor.io/e').to_return(status: 200)

      Monitorio.capture_message('two hosts are down')
      expect(Monitorio.flush(timeout: 2.0)).to be(true)

      expect([first, second, third]).to all(have_been_requested.once)
    end

    it 'does not remember a fallback host that answers an error event with 500' do
      Monitorio.ingest_key = test_ingest_key
      first = stub_request(:post, 'https://ingest.monitor.io/e').to_raise(SocketError).then.to_return(status: 200)
      second = stub_request(:post, 'https://cronitor.link/e').to_return(status: 500)

      2.times do
        Monitorio.capture_message('fallback returned 500')
        expect(Monitorio.flush(timeout: 2.0)).to be(true)
      end

      expect(first).to have_been_requested.twice
      expect(second).to have_been_requested.once
    end

    it 'starts the next error event at a fallback host that answered with 2xx' do
      Monitorio.ingest_key = test_ingest_key
      first = stub_request(:post, 'https://ingest.monitor.io/e').to_raise(SocketError)
      second = stub_request(:post, 'https://cronitor.link/e').to_return(status: 200)

      2.times do
        Monitorio.capture_message('primary is down')
        expect(Monitorio.flush(timeout: 2.0)).to be(true)
      end

      expect(first).to have_been_requested.once
      expect(second).to have_been_requested.twice
    end
  end

  describe 'gzipped envelope transport' do
    it 'sends gzipped Sentry envelope with expected headers and no Authorization header' do
      Monitorio.ingest_key = test_ingest_key
      Monitorio.api_key = 'secret_rest_api_key'
      Monitorio.release = '5.4.0'
      Monitorio.environment = 'production'

      captured_req = nil
      stub = stub_request(:post, envelope_url).to_return do |req|
        captured_req = req
        { status: 200, body: '{}' }
      end

      event_id = Monitorio.capture_message('hello world', level: 'warn')
      expect(event_id).to match(/\A[0-9a-f]{32}\z/)
      expect(Monitorio.flush(timeout: 2.0)).to be(true)
      expect(stub).to have_been_requested.once

      expect(captured_req.headers['Content-Type']).to eq('application/x-sentry-envelope')
      expect(captured_req.headers['Content-Encoding']).to eq('gzip')
      expect(captured_req.headers['User-Agent']).to eq(Monitorio::USER_AGENT)
      expect(captured_req.headers['X-Sentry-Auth']).to eq(
        "Sentry sentry_key=ing_test123, sentry_version=7, sentry_client=monitorio-ruby/#{Monitorio::VERSION}"
      )
      expect(captured_req.headers).not_to have_key('Authorization')

      decoded = decode_envelope(captured_req.body)
      expect(decoded[:headers]['event_id']).to eq(event_id)
      expect(decoded[:headers]['dsn']).to eq('https://ing_test123@ingest.monitor.io/1')
      expect(decoded[:headers]['sdk']).to eq('name' => 'monitorio-ruby', 'version' => Monitorio::VERSION)
      expect(decoded[:item_headers]['type']).to eq('event')
      expect(decoded[:item_headers]['content_type']).to eq('application/json')
      expect(decoded[:payload]['level']).to eq('warning')
      expect(decoded[:payload]['platform']).to eq('ruby')
      expect(decoded[:payload]['release']).to eq('5.4.0')
      expect(decoded[:payload]['environment']).to eq('production')
    end

    it 'does not fall back to api_key when the ingest key is missing' do
      Monitorio.api_key = 'rest_api_key_only'

      event_id = Monitorio.capture_message('should not send')
      expect(event_id).to be_nil
      expect(Monitorio.flush(timeout: 1.0)).to be(true)
      expect(WebMock).not_to have_requested(:any, /monitor\.io|cronitor/)
    end

    it 'swallows HTTP 500 and 429 transport failures without raising' do
      Monitorio.ingest_key = test_ingest_key
      stub_request(:post, envelope_url).to_return(
        { status: 500, body: 'server error' },
        { status: 429, headers: { 'Retry-After' => '30' }, body: 'rate limited' }
      )

      expect(Monitorio.capture_message('first')).to be_a(String)
      expect(Monitorio.capture_message('second')).to be_a(String)
      expect(Monitorio.flush(timeout: 2.0)).to be(true)

      expect(Monitorio.capture_message('dropped while rate limited')).to be_a(String)
      expect(Monitorio.flush(timeout: 2.0)).to be(true)
      expect(WebMock).to have_requested(:post, envelope_url).twice
    end

    it 'does not follow a redirect to another host' do
      Monitorio.ingest_key = test_ingest_key
      stub_request(:post, envelope_url).to_return(status: 302, headers: { 'Location' => 'https://other.example/e' })
      other = stub_request(:any, 'https://other.example/e').to_return(status: 200, body: '{}')

      Monitorio.capture_message('redirected')
      expect(Monitorio.flush(timeout: 2.0)).to be(true)

      expect(WebMock).to have_requested(:post, envelope_url).once
      expect(other).not_to have_been_requested
    end

    it 'logs a failed send once until a send succeeds' do
      Monitorio.ingest_key = test_ingest_key
      log = StringIO.new
      Monitorio.logger = Logger.new(log)
      stub_request(:post, envelope_url)
        .to_raise(Errno::ECONNREFUSED).then
        .to_return(status: 500).then
        .to_return(status: 200, body: '{}').then
        .to_return(status: 500).then
        .to_raise(Errno::ECONNREFUSED)
      stub_request(:post, %r{\Ahttps://(cronitor\.link|monitor\.io)/e\z}).to_raise(Errno::ECONNREFUSED)

      5.times { Monitorio.capture_message('failing') }
      expect(Monitorio.flush(timeout: 2.0)).to be(true)

      expect(WebMock).to have_requested(:post, envelope_url).times(5)
      expect(log.string.lines.length).to eq(2)
      expect(log.string.lines.first).to include('WARN', 'Connection refused')
      expect(log.string.lines.last).to include('WARN', 'HTTP 500')
    end

    it 'reports a rejected ingest key once, as an error' do
      Monitorio.ingest_key = test_ingest_key
      log = StringIO.new
      Monitorio.logger = Logger.new(log)
      stub_request(:post, envelope_url).to_return(status: 401, body: 'unauthorized')

      3.times { Monitorio.capture_message('rejected') }
      expect(Monitorio.flush(timeout: 2.0)).to be(true)

      expect(WebMock).to have_requested(:post, envelope_url).times(3)
      expect(log.string.lines.grep(/ERROR.*Monitorio\.ingest_key/).length).to eq(1)
      expect(log.string.lines.length).to eq(1)
    end
  end

  describe 'oversized response' do
    # WebMock reads the whole body of a real response before the client sees it, so these examples
    # run without it. They connect to 127.0.0.1 only.
    around do |example|
      WebMock.disable!
      example.run
    ensure
      WebMock.enable!
    end

    # A server on 127.0.0.1 that answers one request with the given head and then writes the pieces
    # until the client closes the connection. The queue gets the number of body bytes it could write.
    def serve_once(head, pieces, pause: 0)
      server = TCPServer.new('127.0.0.1', 0)
      written = Queue.new
      thread = Thread.new do
        client = server.accept
        request_head = +''
        request_head << client.readpartial(4096) until request_head.include?("\r\n\r\n")
        client.write(head)
        count = 0
        begin
          pieces.each do |piece|
            client.write(piece)
            count += piece.bytesize
            sleep(pause) if pause.positive?
          end
        rescue SystemCallError, IOError
          nil
        end
        written << count
        client.close
      rescue SystemCallError, IOError
        written << -1
      ensure
        server.close
      end
      [server.addr[1], written, thread]
    end

    def megabytes(count)
      piece = 'x' * 65_536
      Enumerator.new { |out| (count * 16).times { out << piece } }
    end

    it 'stops reading the body of an envelope response after a few kilobytes' do
      head = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: #{64 * 1_048_576}\r\n\r\n"
      port, written, thread = serve_once(head, megabytes(64))
      Monitorio.ingest_key = test_ingest_key
      Monitorio.ingest_url = "http://127.0.0.1:#{port}"
      log = StringIO.new
      Monitorio.logger = Logger.new(log)

      Monitorio.capture_message('answered with a large body')
      expect(Monitorio.flush(timeout: 20.0)).to be(true)
      thread.join(20)

      expect(written.pop).to be_between(1, 32 * 1_048_576)
      expect(log.string).to eq('')
    end

    it 'stops inflating a gzip body after a few kilobytes' do
      gzip = StringIO.new(''.b)
      writer = Zlib::GzipWriter.new(gzip)
      64.times { writer.write("\0" * 1_048_576) }
      writer.close
      body = gzip.string
      pieces = body.scan(/.{1,512}/mn).map { |piece| "#{piece.bytesize.to_s(16)}\r\n#{piece}\r\n" }
      head = "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n\r\n"
      port, written, thread = serve_once(head, pieces, pause: 0.002)
      Monitorio.ingest_key = test_ingest_key
      Monitorio.ingest_url = "http://127.0.0.1:#{port}"

      Monitorio.capture_message('answered with a gzip bomb')
      expect(Monitorio.flush(timeout: 20.0)).to be(true)
      thread.join(20)

      expect(pieces.sum(&:bytesize)).to be > 60_000
      expect(written.pop).to be_between(1, 30_000)
    end

    it 'reads the status and the rate limit headers of a response with a large body' do
      head = "HTTP/1.1 429 Too Many Requests\r\nRetry-After: 7\r\nContent-Length: #{64 * 1_048_576}\r\n\r\n"
      port, written, thread = serve_once(head, megabytes(64))
      Monitorio.ingest_key = test_ingest_key
      Monitorio.ingest_url = "http://127.0.0.1:#{port}"
      log = StringIO.new
      Monitorio.logger = Logger.new(log)

      Monitorio.capture_message('rate limited with a large body')
      expect(Monitorio.flush(timeout: 20.0)).to be(true)
      thread.join(20)

      expect(written.pop).to be_between(1, 32 * 1_048_576)
      expect(log.string).to include('HTTP 429', 'not sending for 7 seconds')
    end

    it 'stops reading the body of a ping response after a few kilobytes' do
      head = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: #{64 * 1_048_576}\r\n\r\n"
      port, written, thread = serve_once(head, megabytes(64))
      Monitorio.ingest_url = "http://127.0.0.1:#{port}"

      expect(Monitorio::Monitor.new('nightly-import').ping(state: 'run')).to be(true)
      thread.join(20)

      expect(written.pop).to be_between(1, 32 * 1_048_576)
    end
  end

  describe 'capture_exception' do
    it 'captures exception with backtrace, source context, and cause chain' do
      Monitorio.ingest_key = test_ingest_key
      captured_body = nil
      stub_request(:post, envelope_url).to_return do |req|
        captured_body = req.body
        { status: 200, body: '{}' }
      end

      event_id = nil
      begin
        begin
          raise ArgumentError, 'root cause'
        rescue ArgumentError
          raise RuntimeError, 'outer failure'
        end
      rescue RuntimeError
        event_id = Monitorio.capture_exception(monitor: 'nightly-sync', tags: { region: 'us-east-1' })
      end

      expect(event_id).to be_a(String)
      expect(Monitorio.flush(timeout: 2.0)).to be(true)

      payload = decode_envelope(captured_body)[:payload]
      expect(payload['tags']['cronitor.monitor']).to eq('nightly-sync')
      expect(payload['tags']['region']).to eq('us-east-1')

      values = payload['exception']['values']
      expect(values.length).to eq(2)
      expect(values[0]['type']).to eq('ArgumentError')
      expect(values[0]['value']).to eq('root cause')
      expect(values[1]['type']).to eq('RuntimeError')
      expect(values[1]['value']).to eq('outer failure')

      frames = values[1]['stacktrace']['frames']
      expect(frames).not_to be_empty
      last_frame = frames.last
      expect(last_frame['filename']).to include('error_tracking_spec.rb')
      expect(last_frame['lineno']).to be_a(Integer)
      expect(last_frame['context_line']).to include('outer failure')
      expect(last_frame['in_app']).to be(true)
    end

    it 'keeps the event when a backtrace path cannot be expanded' do
      Monitorio.ingest_key = test_ingest_key
      captured_body = nil
      stub_request(:post, envelope_url).to_return do |req|
        captured_body = req.body
        { status: 200, body: '{}' }
      end
      error = StandardError.new('odd path')
      error.set_backtrace(["~monitorio_no_such_user/app.rb:3:in `run'"])

      expect(Monitorio.capture_exception(error)).to be_a(String)
      expect(Monitorio.flush(timeout: 2.0)).to be(true)

      frame = decode_envelope(captured_body)[:payload]['exception']['values'].last['stacktrace']['frames'].last
      expect(frame).to include('abs_path' => '~monitorio_no_such_user/app.rb', 'lineno' => 3, 'function' => 'run')
    end

    it 'returns nil when called with no exception outside rescue' do
      Monitorio.ingest_key = test_ingest_key
      expect(Monitorio.capture_exception).to be_nil
    end

    it 'supports monitor-bound capture without raising' do
      Monitorio.ingest_key = test_ingest_key
      captured_body = nil
      stub_request(:post, envelope_url).to_return do |req|
        captured_body = req.body
        { status: 200, body: '{}' }
      end

      monitor = Monitorio::Monitor.new('billing-job', env: 'staging')
      event_id = monitor.capture_exception(StandardError.new('charge failed'))
      expect(event_id).to be_a(String)
      expect(Monitorio.flush(timeout: 2.0)).to be(true)

      payload = decode_envelope(captured_body)[:payload]
      expect(payload['tags']['cronitor.monitor']).to eq('billing-job')
      expect(payload['environment']).to eq('staging')
    end
  end

  describe 'capture_message' do
    it 'captures message with fingerprint, extra, and strict JSON for non-finite floats' do
      Monitorio.ingest_key = test_ingest_key
      captured_body = nil
      stub_request(:post, envelope_url).to_return do |req|
        captured_body = req.body
        { status: 200, body: '{}' }
      end

      event_id = Monitorio.capture_message(
        'Disk 90% full',
        level: 'critical',
        tags: { host: 'worker-1' },
        extra: { mount: '/var', ratio: Float::NAN, limit: Float::INFINITY },
        fingerprint: 'disk-space-warning'
      )

      expect(event_id).to be_a(String)
      expect(Monitorio.flush(timeout: 2.0)).to be(true)

      payload = decode_envelope(captured_body)[:payload]
      expect(payload).not_to have_key('exception')
      expect(payload['level']).to eq('fatal')
      expect(payload['message']).to eq('formatted' => 'Disk 90% full')
      expect(payload['fingerprint']).to eq(['disk-space-warning'])
      expect(payload['extra']['mount']).to eq('/var')
      expect(payload['extra']['ratio']).to eq('NaN')
      expect(payload['extra']['limit']).to eq('Infinity')
    end

    it 'accepts array fingerprints' do
      Monitorio.ingest_key = test_ingest_key
      captured_body = nil
      stub_request(:post, envelope_url).to_return do |req|
        captured_body = req.body
        { status: 200, body: '{}' }
      end

      Monitorio.capture_message('grouped', fingerprint: %w[import timeout])
      expect(Monitorio.flush(timeout: 2.0)).to be(true)

      payload = decode_envelope(captured_body)[:payload]
      expect(payload['fingerprint']).to eq(%w[import timeout])
    end

    it 'caps fingerprint, release, environment and server_name' do
      Monitorio.ingest_key = test_ingest_key
      big = 'x' * (2 * 1024 * 1024)
      Monitorio.release = big
      allow(Socket).to receive(:gethostname).and_return(big)
      captured_body = nil
      stub_request(:post, envelope_url).to_return do |req|
        captured_body = req.body
        { status: 200, body: '{}' }
      end

      Monitorio::Monitor.new('import-orders', env: big).capture_message('big', fingerprint: Array.new(40, big))
      expect(Monitorio.flush(timeout: 5.0)).to be(true)

      payload = decode_envelope(captured_body)[:payload]
      expect(payload['fingerprint'].map(&:length)).to eq([1024] * 32)
      expect(payload['release'].length).to eq(255)
      expect(payload['environment'].length).to eq(255)
      expect(payload['server_name'].length).to eq(255)
    end
  end

  describe 'Monitorio.job integration' do
    before do
      allow_any_instance_of(Monitorio::Monitor).to receive(:ping).and_return(true)
    end

    it 'auto-captures unhandled exceptions and re-raises the original exception' do
      Monitorio.ingest_key = test_ingest_key
      captured_body = nil
      stub = stub_request(:post, envelope_url).to_return do |req|
        captured_body = req.body
        { status: 200, body: '{}' }
      end

      expect do
        Monitorio.job('nightly-import') do
          raise StandardError, 'db timeout'
        end
      end.to raise_error(StandardError, 'db timeout')

      expect(Monitorio.flush(timeout: 2.0)).to be(true)
      expect(stub).to have_been_requested.once

      payload = decode_envelope(captured_body)[:payload]
      expect(payload['tags']['cronitor.monitor']).to eq('nightly-import')
      expect(payload['tags']['cronitor.series']).not_to be_nil
      exc = payload['exception']['values'].last
      expect(exc['mechanism']).to eq('type' => 'monitorio.job', 'handled' => false)
    end

    it 'leaves its own frame out of the captured stack trace' do
      Monitorio.ingest_key = test_ingest_key
      captured_body = nil
      stub_request(:post, envelope_url).to_return do |req|
        captured_body = req.body
        { status: 200, body: '{}' }
      end

      expect do
        Monitorio.job('nightly-import') { raise StandardError.new('db timeout') }
      end.to raise_error(StandardError, 'db timeout')
      expect(Monitorio.flush(timeout: 2.0)).to be(true)

      frames = decode_envelope(captured_body)[:payload]['exception']['values'].last['stacktrace']['frames']
      paths = frames.map { |frame| frame['abs_path'] }
      expect(paths).to include(__FILE__)
      expect(paths).not_to include(File.expand_path('../lib/monitorio.rb', __dir__))
    end

    it 'sends one event when the block captures an exception and re-raises it' do
      Monitorio.ingest_key = test_ingest_key
      bodies = []
      stub_request(:post, envelope_url).to_return do |req|
        bodies << req.body
        { status: 200, body: '{}' }
      end

      expect do
        Monitorio.job('nightly-import') do
          raise StandardError.new('db timeout')
        rescue StandardError => e
          Monitorio.capture_exception(e)
          raise
        end
      end.to raise_error(StandardError, 'db timeout')

      expect(Monitorio.flush(timeout: 2.0)).to be(true)
      expect(bodies.length).to eq(1)
      exc = decode_envelope(bodies.first)[:payload]['exception']['values'].last
      expect(exc['mechanism']).to eq('type' => 'generic', 'handled' => true)
    end

    it 'sends one event, bound to the inner job, when nested jobs fail' do
      Monitorio.ingest_key = test_ingest_key
      bodies = []
      stub_request(:post, envelope_url).to_return do |req|
        bodies << req.body
        { status: 200, body: '{}' }
      end

      expect do
        Monitorio.job('outer-job') do
          Monitorio.job('inner-job') { raise StandardError.new('db timeout') }
        end
      end.to raise_error(StandardError, 'db timeout')

      expect(Monitorio.flush(timeout: 2.0)).to be(true)
      expect(bodies.length).to eq(1)
      expect(decode_envelope(bodies.first)[:payload]['tags']['cronitor.monitor']).to eq('inner-job')
    end

    it 'sends an event for every explicit capture of the same exception' do
      Monitorio.ingest_key = test_ingest_key
      stub = stub_request(:post, envelope_url).to_return(status: 200, body: '{}')
      error = StandardError.new('db timeout')

      2.times { expect(Monitorio.capture_exception(error)).to be_a(String) }

      expect(Monitorio.flush(timeout: 2.0)).to be(true)
      expect(stub).to have_been_requested.twice
    end

    it 'raises the block exception when auto-capture itself fails' do
      Monitorio.ingest_key = test_ingest_key
      allow(Monitorio::Capture).to receive(:_capture_exception).and_raise(TypeError, 'capture bug')

      expect do
        Monitorio.job('nightly-import') { raise StandardError.new('db timeout') }
      end.to raise_error(StandardError, 'db timeout')
    end

    it 'returns the block result on success' do
      result = Monitorio.job('ok-job') { 42 }
      expect(result).to eq(42)
    end

    it 'supports per-call opt-out via capture_exceptions: false' do
      Monitorio.ingest_key = test_ingest_key
      stub = stub_request(:post, envelope_url).to_return(status: 200, body: '{}')

      expect do
        Monitorio.job('opt-out-job', capture_exceptions: false) do
          raise StandardError, 'ignored'
        end
      end.to raise_error(StandardError, 'ignored')

      expect(Monitorio.flush(timeout: 1.0)).to be(true)
      expect(stub).not_to have_been_requested
    end

    it 'supports global opt-out via Monitorio.capture_exceptions = false' do
      Monitorio.ingest_key = test_ingest_key
      Monitorio.capture_exceptions = false
      stub = stub_request(:post, envelope_url).to_return(status: 200, body: '{}')

      expect do
        Monitorio.job('global-opt-out') { raise StandardError, 'ignored' }
      end.to raise_error(StandardError, 'ignored')

      expect(Monitorio.flush(timeout: 1.0)).to be(true)
      expect(stub).not_to have_been_requested
    end

    it 'skips auto-capture when no ingest key is configured' do
      expect(Monitorio::Capture).not_to receive(:_capture_exception)

      expect do
        Monitorio.job('no-key-job') { raise StandardError, 'still re-raised' }
      end.to raise_error(StandardError, 'still re-raised')
    end
  end

  describe 'Monitorio.flush' do
    it 'returns false when the worker does not drain before timeout' do
      gate = Queue.new
      slow_transport = Monitorio::Ingest::Transport.new(
        send: lambda do |_url, _data, _headers, _timeout|
          gate.pop
          Struct.new(:code, :headers).new(200, {})
        end
      )
      Monitorio::Ingest.set_transport(slow_transport)
      Monitorio.ingest_key = test_ingest_key

      expect(Monitorio.capture_message('slow')).to be_a(String)
      expect(Monitorio.flush(timeout: 0.05)).to be(false)

      gate.push(:release)
      expect(Monitorio.flush(timeout: 2.0)).to be(true)
    end
  end

  describe 'ErrorApp and ErrorGroup REST resources' do
    it 'creates, lists, updates, rotates key, and deletes an ErrorApp' do
      stub_request(:post, 'https://monitor.io/api/error-apps')
        .with(
          basic_auth: [test_api_key, ''],
          body: { name: 'Billing API' }.to_json
        )
        .to_return(
          status: 201,
          body: { key: 'app_123', name: 'Billing API', ingest_key: 'ing_1', ingest_url: 'https://ingest.monitor.io' }.to_json
        )

      app = Monitorio::ErrorApp.create(name: 'Billing API')
      expect(app.key).to eq('app_123')
      expect(app.ingest_key).to eq('ing_1')

      stub_request(:patch, 'https://monitor.io/api/error-apps/app_123')
        .with(body: { name: 'Payments API' }.to_json)
        .to_return(
          status: 200,
          body: { key: 'app_123', name: 'Payments API', ingest_key: 'ing_1', ingest_url: 'https://ingest.monitor.io' }.to_json
        )

      app.update(name: 'Payments API')
      expect(app.name).to eq('Payments API')

      stub_request(:post, 'https://monitor.io/api/error-apps/app_123/rotate-key')
        .to_return(
          status: 200,
          body: { key: 'app_123', name: 'Payments API', ingest_key: 'ing_2', ingest_url: 'https://ingest.monitor.io' }.to_json
        )

      rotated = app.rotate_key
      expect(rotated).to equal(app)
      expect(app.ingest_key).to eq('ing_2')

      stub_request(:delete, 'https://monitor.io/api/error-apps/app_123')
        .to_return(status: 204, body: '')

      expect(app.delete).to be(true)
    end

    it 'auto-paginates ErrorApp.list and guards against non-positive page_size' do
      stub_request(:get, 'https://monitor.io/api/error-apps')
        .with(query: { page: '1', pageSize: '2' })
        .to_return(status: 200, body: { error_apps: [{ key: 'app_1' }, { key: 'app_2' }] }.to_json)
      stub_request(:get, 'https://monitor.io/api/error-apps')
        .with(query: { page: '2', pageSize: '2' })
        .to_return(status: 200, body: { error_apps: [{ key: 'app_3' }] }.to_json)

      apps = Monitorio::ErrorApp.list(page: 1, page_size: 2, auto_paginate: true)
      expect(apps.map(&:key)).to eq(%w[app_1 app_2 app_3])

      zero_stub = stub_request(:get, 'https://monitor.io/api/error-apps')
                  .with(query: { page: '1', pageSize: '50' })
                  .to_return(status: 200, body: { apps: Array.new(50) { |i| { key: "app_#{i}" } } }.to_json)

      guarded = Monitorio::ErrorApp.list(page_size: 0, auto_paginate: true)
      expect(guarded.length).to eq(50)
      expect(zero_stub).to have_been_requested.once
    end

    it 'does not loop on fractional or non-finite page_size with auto_paginate' do
      expect(Monitorio::ErrorTrackingAPI.positive_page_size?(0.5)).to be(false)
      expect(Monitorio::ErrorTrackingAPI.positive_page_size?(Float::INFINITY)).to be(false)
      expect(Monitorio::ErrorTrackingAPI.positive_page_size?(Float::NAN)).to be(false)
      expect(Monitorio::ErrorTrackingAPI.normalize_page_size(0.5)).to eq(50)
      expect(Monitorio::ErrorTrackingAPI.normalize_page_size(Float::INFINITY)).to eq(50)

      app_stub = stub_request(:get, 'https://monitor.io/api/error-apps')
                 .with(query: { page: '1', pageSize: '50' })
                 .to_return(status: 200, body: { apps: Array.new(50) { |i| { key: "app_#{i}" } } }.to_json)

      apps = Monitorio::ErrorApp.list(page_size: 0.5, auto_paginate: true)
      expect(apps.length).to eq(50)
      expect(app_stub).to have_been_requested.once

      group_stub = stub_request(:get, 'https://monitor.io/api/errors')
                   .with(query: { 'page' => '1', 'pageSize' => '50' })
                   .to_return(status: 200, body: { errors: Array.new(50) { |i| { key: "err_#{i}" } } }.to_json)

      groups = Monitorio::ErrorGroup.list(page_size: 0.5, auto_paginate: true)
      expect(groups.length).to eq(50)
      expect(group_stub).to have_been_requested.once
    end

    it 'returns every row when auto-paginating with a page size above the API maximum' do
      clamped_page = lambda do |request|
        query = request.uri.query_values
        size = [query['pageSize'].to_i, 200].min
        first = (query['page'].to_i - 1) * size
        rows = (first...[first + size, 250].min).map { |i| { key: "row_#{i}" } }
        { status: 200, body: { page: query['page'].to_i, page_size: size, total_count: 250, data: rows }.to_json }
      end
      stub_request(:get, 'https://monitor.io/api/error-apps').with(query: hash_including({})).to_return(clamped_page)
      stub_request(:get, 'https://monitor.io/api/errors').with(query: hash_including({})).to_return(clamped_page)

      expect(Monitorio::ErrorApp.list(page_size: 500, auto_paginate: true).length).to eq(250)
      expect(Monitorio::ErrorGroup.list(page_size: 500, auto_paginate: true).length).to eq(250)
    end

    it 'raises ErrorAppNotFound on 404' do
      stub_request(:get, 'https://monitor.io/api/error-apps/missing')
        .to_return(status: 404, body: 'Not Found')

      expect { Monitorio::ErrorApp.new('missing').data }.to raise_error(Monitorio::ErrorAppNotFound)
    end

    it 'lists, fetches, updates ErrorGroups and retrieves events' do
      stub_request(:get, 'https://monitor.io/api/errors')
        .with(
          query: {
            'app' => 'app_123',
            'env' => 'production',
            'status' => 'open',
            'end' => '2026-01-02T00:00:00Z',
            'orderBy' => 'last_seen',
            'page' => '1',
            'pageSize' => '25'
          }
        )
        .to_return(
          status: 200,
          body: { errors: [{ key: 'err_1', title: 'ZeroDivisionError' }] }.to_json
        )

      groups = Monitorio::ErrorGroup.list(
        app: 'app_123',
        env: 'production',
        status: 'open',
        end: '2026-01-02T00:00:00Z',
        order_by: 'last_seen',
        page_size: 25
      )
      expect(groups.length).to eq(1)
      expect(groups.first.key).to eq('err_1')

      stub_request(:patch, 'https://monitor.io/api/errors/err_1')
        .with(body: { status: 'resolved', env: 'production' }.to_json)
        .to_return(status: 200, body: { key: 'err_1', status: 'resolved' }.to_json)

      group = Monitorio::ErrorGroup.new('err_1')
      group.update(status: 'resolved', env: 'production')
      expect(group.data[:status]).to eq('resolved')

      stub_request(:get, 'https://monitor.io/api/errors/err_1/events')
        .with(query: { 'limit' => '10', 'env' => 'production' })
        .to_return(status: 200, body: { data: [{ event_id: 'evt_1' }] }.to_json)

      events = group.events(env: 'production', limit: 10)
      expect(events['data'].first['event_id']).to eq('evt_1')

      stub_request(:get, 'https://monitor.io/api/errors/err_1/events/evt_1')
        .to_return(status: 200, body: { event_id: 'evt_1', level: 'error' }.to_json)

      event = group.event('evt_1')
      expect(event['event_id']).to eq('evt_1')
    end

    it 'raises ErrorGroupNotFound on 404' do
      stub_request(:get, 'https://monitor.io/api/errors/missing')
        .to_return(status: 404, body: 'Not Found')

      expect { Monitorio::ErrorGroup.new('missing').data }.to raise_error(Monitorio::ErrorGroupNotFound)
    end
  end

  describe 'keys in inspect output' do
    let(:secret_api_key) { 'a9c1a9c1a9c1a9c1a9c1a9c1a9c1a9c1' }
    let(:secret_ingest_key) { '1a2b3c4d5e6f70811a2b3c4d5e6f7081' }

    def printed(object)
      require 'pp'
      [object.inspect, object.to_s, PP.pp(object, +''), [object].inspect].join("\n")
    end

    it 'does not show the API key of a Monitor' do
      monitor = Monitorio::Monitor.new('nightly-import', api_key: secret_api_key, env: 'staging')
      monitor.data = { key: 'nightly-import', name: 'Nightly import' }

      expect(printed(monitor)).not_to include(secret_api_key)
      expect(monitor.inspect).to include('Monitorio::Monitor', 'nightly-import', 'staging', '[Filtered]')
      expect(monitor.api_key).to eq(secret_api_key)
    end

    it 'does not show the API key or the ingest key of an ErrorApp' do
      app = Monitorio::ErrorApp.new('app_123', api_key: secret_api_key)
      app.data = { key: 'app_123', name: 'Billing API', ingest_key: secret_ingest_key }

      expect(printed(app)).not_to include(secret_api_key)
      expect(printed(app)).not_to include(secret_ingest_key)
      expect(app.inspect).to include('Monitorio::ErrorApp', 'app_123', '[Filtered]')
      expect(app.ingest_key).to eq(secret_ingest_key)
    end

    it 'does not show the API key of an ErrorGroup' do
      group = Monitorio::ErrorGroup.new('grp_9', api_key: secret_api_key)
      group.data = { key: 'grp_9', status: 'unresolved' }

      expect(printed(group)).not_to include(secret_api_key)
      expect(group.inspect).to include('Monitorio::ErrorGroup', 'grp_9', '[Filtered]')
    end

    it 'shows nil for an API key that is not set' do
      Monitorio.api_key = nil

      expect(Monitorio::Monitor.new('nightly-import').inspect).to include('api_key=nil')
    end
  end

  describe 'error monitor type and YAML config' do
    it 'accepts errors as a top-level YAML key in read_config' do
      data = Monitorio.read_config('./spec/support/monitorio.yaml')
      expect(data['errors']['billing-errors']['assertions']).to include('error.new = 0')
    end

    it 'names the monitor type error and its YAML key errors' do
      expect(Monitorio::MONITOR_TYPES).to include('error')
      expect(Monitorio::YAML_KEYS).to eq(%w[jobs heartbeats checks errors])
    end

    it 'supports type: error in Monitor.put' do
      error_monitor = {
        type: 'error',
        key: 'new-billing-errors',
        error: { apps: ['app_0123456789abcdef'] },
        assertions: ['error.new = 0'],
        notify: ['devops-alerts-slack']
      }
      stub_request(:put, 'https://monitor.io/api/monitors')
        .with(body: { monitors: [error_monitor], rollback: false }.to_json)
        .to_return(status: 200, body: { monitors: [error_monitor] }.to_json)

      monitor = Monitorio::Monitor.put(error_monitor)
      expect(monitor.key).to eq('new-billing-errors')
      expect(monitor.data[:type]).to eq('error')
    end
  end
end
