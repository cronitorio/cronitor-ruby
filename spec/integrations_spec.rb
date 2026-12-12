# frozen_string_literal: true

require 'spec_helper'
require 'rack'
require 'rake'
require 'stringio'
require 'monitorio/rack'
require 'monitorio/rake'
require 'monitorio/sidekiq'
require 'monitorio/active_job'
require 'monitorio/rails'

RSpec.describe 'Monitorio framework integrations' do
  let(:captured_events) { [] }
  let(:flushed) { [] }
  let(:stub_transport) do
    events = captured_events
    flush_calls = flushed
    Class.new do
      define_method(:submit_event) do |event|
        events << event
        true
      end

      define_method(:flush) do |timeout: 2.0|
        flush_calls << timeout
        true
      end
    end.new
  end

  around do |example|
    saved = {
      api_key: Monitorio.api_key,
      ingest_key: Monitorio.ingest_key,
      environment: Monitorio.environment,
      capture_exceptions: Monitorio.capture_exceptions,
      auto_discover_sidekiq: Monitorio.auto_discover_sidekiq,
      send_default_pii: Monitorio.send_default_pii,
      excluded_exceptions: Monitorio.excluded_exceptions.dup,
      rails_error_subscriber: Monitorio.rails_error_subscriber,
      logger: Monitorio.logger
    }
    previous_transport = Monitorio::Ingest.set_transport(stub_transport)
    Monitorio::Scope.reset!
    Monitorio::Sidekiq.reset_state_for_test!
    Monitorio.logger = Logger.new(StringIO.new)
    Monitorio.api_key = nil
    Monitorio.ingest_key = 'ing_test_integrations'
    Monitorio.capture_exceptions = true
    Monitorio.auto_discover_sidekiq = true
    Monitorio.send_default_pii = false
    Monitorio.excluded_exceptions = Monitorio::DEFAULT_EXCLUDED_EXCEPTIONS.dup
    Monitorio.rails_error_subscriber = true

    example.run
  ensure
    Monitorio::Scope.reset!
    Monitorio::Sidekiq.reset_state_for_test!
    Monitorio::Ingest.set_transport(previous_transport)
    saved.each { |k, v| Monitorio.public_send("#{k}=", v) }
  end

  describe 'Rack integration' do
    it 'captures raised exceptions with request data, rewinds body, and strips PII by default' do
      body_in_app = nil
      inner_app = lambda do |env|
        body_in_app = env['rack.input'].read
        raise RuntimeError, 'checkout exploded'
      end
      app = Monitorio::Rack::CaptureExceptions.new(inner_app)

      payload = JSON.generate(order_id: 42, password: 's3cr3t', card_number: '4111-1111-1111-1111')
      env = Rack::MockRequest.env_for(
        'https://shop.example.com/orders/42?page=2&api_key=sk_live_999',
        method: 'POST',
        input: payload,
        'CONTENT_TYPE' => 'application/json',
        'HTTP_AUTHORIZATION' => 'Bearer top-secret',
        'HTTP_COOKIE' => 'session_id=abc123; theme=dark',
        'HTTP_X_API_KEY' => 'key-123',
        'HTTP_X_FORWARDED_FOR' => '203.0.113.5, 10.0.0.1',
        'HTTP_X_REAL_IP' => '203.0.113.5',
        'HTTP_X_REQUEST_ID' => 'req-777',
        'REMOTE_ADDR' => '198.51.100.2'
      )

      expect { app.call(env) }.to raise_error(RuntimeError, 'checkout exploded')
      expect(body_in_app).to eq(payload)
      expect(captured_events.length).to eq(1)

      event = captured_events.first
      expect(event['transaction']).to eq('/orders/42')
      expect(event['exception']['values'].last['mechanism']).to eq('type' => 'rack', 'handled' => false)
      expect(event).not_to have_key('user')

      req = event['request']
      expect(req['url']).to eq('https://shop.example.com/orders/42')
      expect(req['method']).to eq('POST')
      expect(req['query_string']).to eq('page=[Filtered]&api_key=[Filtered]')
      expect(req).not_to have_key('data')
      expect(req['env']).to eq('SERVER_NAME' => 'shop.example.com', 'SERVER_PORT' => '443')
      expect(req).not_to have_key('cookies')

      headers = req['headers']
      expect(headers['Authorization']).to eq('[Filtered]')
      expect(headers['Cookie']).to eq('[Filtered]')
      expect(headers['X-Api-Key']).to eq('[Filtered]')
      expect(headers['X-Request-Id']).to eq('req-777')
      expect(headers).not_to have_key('X-Forwarded-For')
      expect(headers).not_to have_key('X-Real-Ip')
    end

    it 'skips bodies larger than 10 KB and non-form/JSON content types' do
      app = Monitorio::Rack::CaptureExceptions.new(->(_env) { raise StandardError, 'boom' })

      large_env = Rack::MockRequest.env_for(
        '/upload',
        method: 'POST',
        input: JSON.generate(blob: 'x' * 12_000),
        'CONTENT_TYPE' => 'application/json'
      )
      expect { app.call(large_env) }.to raise_error(StandardError, 'boom')
      expect(captured_events.last['request']).not_to have_key('data')

      binary_env = Rack::MockRequest.env_for(
        '/raw',
        method: 'POST',
        input: 'hello',
        'CONTENT_TYPE' => 'application/octet-stream'
      )
      expect { app.call(binary_env) }.to raise_error(StandardError, 'boom')
      expect(captured_events.last['request']).not_to have_key('data')
    end

    it 'includes cookies and user.ip_address when send_default_pii is true without overwriting user ip' do
      Monitorio.send_default_pii = true

      app = Monitorio::Rack::CaptureExceptions.new(->(_env) { raise StandardError, 'pii boom' })
      env = Rack::MockRequest.env_for(
        '/profile',
        'HTTP_COOKIE' => 'theme=dark',
        'HTTP_AUTHORIZATION' => 'Bearer secret',
        'HTTP_X_FORWARDED_FOR' => '203.0.113.9, 10.0.0.1',
        'REMOTE_ADDR' => '198.51.100.2'
      )

      expect { app.call(env) }.to raise_error(StandardError, 'pii boom')
      event = captured_events.first
      expect(event['user']).to eq('ip_address' => '203.0.113.9')
      expect(event['request']['cookies']).to eq('theme' => 'dark')
      expect(event['request']['headers']['Authorization']).to eq('[Filtered]')

      explicit_ip_app = Monitorio::Rack::CaptureExceptions.new(lambda do |_e|
        Monitorio.set_user(id: 'u1', ip_address: '1.1.1.1')
        raise StandardError, 'explicit ip'
      end)
      expect { explicit_ip_app.call(env) }.to raise_error(StandardError, 'explicit ip')
      expect(captured_events.last['user']).to eq('id' => 'u1', 'ip_address' => '1.1.1.1')
    end

    it 'captures Sinatra 5xx errors from sinatra.error with route pattern transaction and skips 4xx' do
      sinatra_like_app = lambda do |env|
        if env['PATH_INFO'].start_with?('/orders/')
          env['sinatra.route'] = 'POST /orders/:id/charge'
          env['sinatra.error'] = RuntimeError.new('charge failed')
          [500, { 'Content-Type' => 'text/plain' }, ['error']]
        else
          env['sinatra.error'] = StandardError.new('not found')
          [404, { 'Content-Type' => 'text/plain' }, ['not found']]
        end
      end

      app = Monitorio::Rack::CaptureExceptions.new(sinatra_like_app)
      request = Rack::MockRequest.new(app)
      res_500 = request.post('/orders/99/charge')
      expect(res_500.status).to eq(500)
      expect(captured_events.length).to eq(1)
      expect(captured_events.first['transaction']).to eq('/orders/:id/charge')
      expect(captured_events.first['exception']['values'].last['value']).to eq('charge failed')

      res_404 = request.get('/does-not-exist')
      expect(res_404.status).to eq(404)
      expect(captured_events.length).to eq(1)
    end

    it 'fails closed on deep nesting beyond max depth for JSON, form, query string, and filter_and_truncate' do
      Monitorio.send_default_pii = true
      deep = 22.times.reduce('password' => 'hunter2') { |acc, i| { "l#{i}" => acc } }
      app = Monitorio::Rack::CaptureExceptions.new(->(_env) { raise RuntimeError, 'deep boom' })

      json_env = Rack::MockRequest.env_for(
        '/deep',
        method: 'POST',
        'CONTENT_TYPE' => 'application/json',
        input: JSON.generate(deep)
      )
      expect { app.call(json_env) }.to raise_error(RuntimeError, 'deep boom')
      expect(JSON.generate(captured_events.last['request']['data'])).not_to include('hunter2')
      expect(JSON.generate(captured_events.last['request']['data'])).to include('[Filtered]')

      qs_env = Rack::MockRequest.env_for("/deep?a#{'[b]' * 22}[password]=hunter2")
      expect { app.call(qs_env) }.to raise_error(RuntimeError, 'deep boom')
      expect(captured_events.last['request']['query_string']).not_to include('hunter2')
      expect(captured_events.last['request']['query_string']).to include('[Filtered]')

      form_env = Rack::MockRequest.env_for(
        '/deep',
        method: 'POST',
        'CONTENT_TYPE' => 'application/x-www-form-urlencoded',
        input: "u#{'[b]' * 22}[password]=hunter2"
      )
      expect { app.call(form_env) }.to raise_error(RuntimeError, 'deep boom')
      expect(JSON.generate(captured_events.last['request']['data'])).not_to include('hunter2')
      expect(JSON.generate(captured_events.last['request']['data'])).to include('[Filtered]')

      truncated = Monitorio::Filtering.filter_and_truncate([deep])
      expect(truncated.inspect).not_to include('hunter2')
      expect(truncated.inspect).to include('[Filtered]')
    end
  end

  describe 'Sidekiq integration' do
    let(:middleware) { Monitorio::Sidekiq::ServerMiddleware.new }
    let(:job_payload) do
      {
        'class' => 'BillingWorker',
        'queue' => 'critical',
        'args' => [42, { 'token' => 'secret-tok', 'note' => 'a' * 600 }],
        'jid' => 'jid_123456',
        'retry' => true,
        'retry_count' => 1,
        'error_class' => 'Timeout::Error',
        'created_at' => 1_725_992_760.5,
        'enqueued_at' => 1_725_992_761.0
      }
    end

    it 'does not define Sidekiq::Cronitor' do
      expect(defined?(::Sidekiq::Cronitor)).to be_nil
    end

    it 'captures exceptions and sends pings with ingest_key only (no api_key), and filters/truncates args' do
      Monitorio.send_default_pii = true
      ping_states = []
      allow_any_instance_of(Monitorio::Monitor).to receive(:ping) { |_m, params| ping_states << params[:state] }
      expect do
        middleware.call(nil, job_payload, 'critical') { raise RuntimeError, 'stripe down' }
      end.to raise_error(RuntimeError, 'stripe down')

      expect(ping_states).to eq(%w[run fail])
      expect(captured_events.length).to eq(1)
      event = captured_events.first
      expect(event['transaction']).to eq('Sidekiq/BillingWorker')
      expect(event['exception']['values'].last['mechanism']).to eq('type' => 'sidekiq', 'handled' => false)
      expect(event['tags']).to include('jid' => 'jid_123456', 'queue' => 'critical', 'cronitor.monitor' => 'BillingWorker')

      ctx = event['contexts']['sidekiq']
      expect(ctx['class']).to eq('BillingWorker')
      expect(ctx['jid']).to eq('jid_123456')
      expect(ctx['queue']).to eq('critical')
      expect(ctx['retry']).to be(true)
      expect(ctx['retry_count']).to eq(1)
      expect(ctx['error_class']).to eq('Timeout::Error')
      expect(ctx['args'][0]).to eq(42)
      expect(ctx['args'][1]['token']).to eq('[Filtered]')
      expect(ctx['args'][1]['note'].length).to eq(Monitorio::Filtering::DEFAULT_MAX_STRING_LENGTH)
    end

    it 'removes secrets from the message of the fail ping' do
      Monitorio.api_key = 'api_key_123'
      ping_calls = []
      allow_any_instance_of(Monitorio::Monitor).to receive(:ping) { |_m, params| ping_calls << params }
      text = 'connect to redis://worker:redispass77@cache.internal:6379 failed, api_key=sk_live_abc123 for jane@mail.example.test'

      expect do
        middleware.call(nil, job_payload.merge('monitorio_key' => 'billing-sync'), 'critical') { raise text }
      end.to raise_error(RuntimeError, text)

      expect(ping_calls.map { |params| params[:state] }).to eq(%w[run fail])
      expect(ping_calls.last[:message])
        .to eq('connect to redis://[Filtered]@cache.internal:6379 failed, api_key=[Filtered] for jane@mail.example.test')
    end

    it 'captures errors for monitorio_disabled jobs and uses wrapped ActiveJob class name' do
      Monitorio.api_key = 'api_key_123'
      ping_calls = []
      allow_any_instance_of(Monitorio::Monitor).to receive(:ping) { |_m, params| ping_calls << params }

      disabled_payload = job_payload.merge(
        'class' => 'ActiveJob::QueueAdapters::SidekiqAdapter::JobWrapper',
        'wrapped' => 'SendReceiptJob',
        'monitorio_disabled' => true
      )

      expect do
        middleware.call(nil, disabled_payload, 'mailers') { raise StandardError, 'smtp error' }
      end.to raise_error(StandardError, 'smtp error')

      expect(ping_calls).to be_empty
      expect(captured_events.length).to eq(1)
      expect(captured_events.first['transaction']).to eq('Sidekiq/SendReceiptJob')
      expect(captured_events.first['tags']).not_to have_key('cronitor.monitor')
    end

    it 'sends run/complete/fail pings and links monitor/series tags when monitored' do
      Monitorio.api_key = 'api_key_123'
      ping_calls = []
      allow_any_instance_of(Monitorio::Monitor).to receive(:ping) do |monitor, params|
        ping_calls << [monitor.key, params]
        true
      end

      monitored_payload = job_payload.merge('monitorio_key' => 'billing-sync')
      result = middleware.call(nil, monitored_payload, 'critical') { :ok }
      expect(result).to eq(:ok)
      expect(ping_calls.map { |k, p| [k, p[:state]] }).to eq([%w[billing-sync run], %w[billing-sync complete]])
      expect(ping_calls[0][1][:series]).not_to be_nil
      expect(ping_calls[0][1][:series]).to eq(ping_calls[1][1][:series])

      ping_calls.clear
      expect do
        middleware.call(nil, monitored_payload, 'critical') { raise RuntimeError, 'card failed' }
      end.to raise_error(RuntimeError, 'card failed')

      expect(ping_calls.map { |k, p| [k, p[:state]] }).to eq([%w[billing-sync run], %w[billing-sync fail]])
      fail_series = ping_calls.last[1][:series]
      expect(captured_events.length).to eq(1)
      expect(captured_events.first['tags']).to include(
        'cronitor.monitor' => 'billing-sync',
        'cronitor.series' => fail_series.to_s,
        'jid' => 'jid_123456',
        'queue' => 'critical'
      )
    end

    it 'respects monitorio_* and legacy cronitor_* options, deprecated hash, and auto_discover_sidekiq' do
      Monitorio.api_key = 'api_key_123'
      Monitorio.auto_discover_sidekiq = false

      expect(middleware.send(:should_ping?, job_payload)).to be(false)
      expect(middleware.send(:should_ping?, job_payload.merge('cronitor_enabled' => true))).to be(true)

      Monitorio.auto_discover_sidekiq = true
      deprecated = job_payload.merge('cronitor' => { 'key' => 'legacy-key', 'disabled' => true })
      expect(middleware.send(:job_key, deprecated)).to eq('legacy-key')
      expect(middleware.send(:should_ping?, deprecated)).to be(false)
      expect(middleware.send(:should_ping?, deprecated.merge('cronitor_disabled' => false))).to be(true)

      expect(middleware.send(:job_key, job_payload.merge('monitorio_key' => 'mon-key', 'cronitor_key' => 'cro-key')))
        .to eq('mon-key')
      expect(middleware.send(:should_ping?, job_payload.merge('monitorio_disabled' => true))).to be(false)
      Monitorio.auto_discover_sidekiq = false
      expect(middleware.send(:should_ping?, job_payload.merge('monitorio_enabled' => true))).to be(true)
    end

    it 'auto-registers middleware without duplicating and respects auto_enable = false' do
      chain = Class.new do
        attr_reader :entries

        def initialize
          @entries = []
        end

        def exists?(klass)
          @entries.include?(klass)
        end

        def add(klass)
          @entries.delete(klass)
          @entries << klass
        end

        def remove(klass)
          @entries.delete(klass)
        end
      end.new

      fake_config = double('SidekiqConfig')
      allow(fake_config).to receive(:server_middleware).and_yield(chain)
      fake_sidekiq = Module.new
      fake_sidekiq.define_singleton_method(:configure_server) { |&blk| blk.call(fake_config) }
      stub_const('Sidekiq', fake_sidekiq)

      Monitorio::Sidekiq.install!
      Monitorio::Sidekiq.install!
      chain.add(Monitorio::Sidekiq::ServerMiddleware)
      expect(chain.entries).to eq([Monitorio::Sidekiq::ServerMiddleware])

      Monitorio::Sidekiq.auto_enable = false
      expect(chain.entries).to be_empty

      Monitorio::Sidekiq.install!
      expect(chain.entries).to be_empty
    end

    it 'exposes Monitorio::Sidekiq.auto_enable before Sidekiq is loaded' do
      expect(defined?(::Sidekiq)).to be_nil
      expect(Monitorio::Sidekiq.auto_enable).to be(true)

      Monitorio::Sidekiq.auto_enable = false
      expect(Monitorio::Sidekiq.auto_enable).to be(false)
    end

    it 'suppresses only pings when legacy Sidekiq::Cronitor::ServerMiddleware is present, preserving scope and capture' do
      Monitorio.api_key = 'api_key_123'
      ping_calls = []
      allow_any_instance_of(Monitorio::Monitor).to receive(:ping) { |_m, params| ping_calls << params }

      legacy_mod = Module.new
      legacy_mw = Class.new
      legacy_mod.const_set(:ServerMiddleware, legacy_mw)
      fake_sidekiq = Module.new
      fake_sidekiq.const_set(:Cronitor, legacy_mod)

      entry_struct = Struct.new(:klass)
      chain = double('Chain', entries: [entry_struct.new(Monitorio::Sidekiq::ServerMiddleware),
                                        entry_struct.new(legacy_mw)])
      fake_cfg = double('SidekiqConfig', server_middleware: chain)
      fake_sidekiq.define_singleton_method(:default_configuration) { fake_cfg }
      stub_const('Sidekiq', fake_sidekiq)

      # First job mutates scope; state must not leak to the next job
      result = middleware.call(nil, job_payload.merge('monitorio_disabled' => true), 'critical') do
        Monitorio.set_user(id: 'prev-user')
        Monitorio.set_tag('tenant', 'prev-tenant')
        Monitorio.add_breadcrumb('prev-crumb')
        :yielded
      end
      expect(result).to eq(:yielded)
      expect(ping_calls).to be_empty

      # Disabled/unmonitored job still captures with sidekiq context and clean scope
      expect do
        middleware.call(nil, job_payload.merge('monitorio_disabled' => true), 'critical') do
          raise RuntimeError, 'disabled boom'
        end
      end.to raise_error(RuntimeError, 'disabled boom')

      expect(ping_calls).to be_empty
      expect(captured_events.length).to eq(1)
      disabled_event = captured_events.last
      expect(disabled_event['transaction']).to eq('Sidekiq/BillingWorker')
      expect(disabled_event['exception']['values'].last['mechanism']).to eq('type' => 'sidekiq', 'handled' => false)
      expect(disabled_event['contexts']).to have_key('sidekiq')
      expect(disabled_event['tags']).to include('jid' => 'jid_123456', 'queue' => 'critical')
      expect(disabled_event).not_to have_key('user')
      expect(disabled_event['tags']).not_to have_key('tenant')

      # Monitored job where legacy 3.10.0 sends the pings, without a series: one event, with the monitor
      # tag and without a series tag that no ping has
      expect do
        middleware.call(nil, job_payload, 'critical') do
          prev = Monitorio::Capture.bind_job('BillingWorker', nil, nil)
          begin
            raise RuntimeError, 'monitored boom'
          rescue StandardError => e
            Monitorio.capture_job_exception(e, 'BillingWorker', nil, nil, nil)
            raise
          ensure
            Monitorio::Capture.unbind_job(prev)
          end
        end
      end.to raise_error(RuntimeError, 'monitored boom')

      expect(ping_calls).to be_empty
      expect(captured_events.length).to eq(2)
      monitored_event = captured_events.last
      expect(monitored_event['transaction']).to eq('Sidekiq/BillingWorker')
      expect(monitored_event['exception']['values'].last['mechanism']).to eq('type' => 'sidekiq', 'handled' => false)
      expect(monitored_event['tags']).to include('cronitor.monitor' => 'BillingWorker', 'jid' => 'jid_123456')
      expect(monitored_event['tags']).not_to have_key('cronitor.series')
    end

    it 'steps aside for a subclass in the live chain and tolerates 3.10 ping overrides without series' do
      Monitorio.api_key = 'api_key_123'
      ping_calls = []

      subclass = Class.new(Monitorio::Sidekiq::ServerMiddleware) do
        define_method(:ping) do |job_payload:, state:, message: nil|
          ping_calls << [job_payload['class'], state, message]
        end
        private :ping
      end

      entry_struct = Struct.new(:klass)
      chain = double('Chain', entries: [entry_struct.new(Monitorio::Sidekiq::ServerMiddleware),
                                        entry_struct.new(subclass)])
      fake_cfg = double('SidekiqConfig', server_middleware: chain)
      fake_sidekiq = Module.new
      fake_sidekiq.define_singleton_method(:default_configuration) { fake_cfg }
      stub_const('Sidekiq', fake_sidekiq)

      expect(middleware.call(nil, job_payload, 'critical') { :from_parent }).to eq(:from_parent)
      expect(ping_calls).to be_empty

      sub_instance = subclass.new
      expect(sub_instance.call(nil, job_payload, 'critical') { :from_subclass }).to eq(:from_subclass)
      expect(ping_calls).to eq([['BillingWorker', 'run', nil], ['BillingWorker', 'complete', nil]])
    end

    it 'checks middleware_registered? without calling Sidekiq.configure_server or growing config_blocks' do
      config_blocks = []
      chain = double('Chain', exists?: false, entries: [])
      fake_cfg = double('SidekiqConfig', server_middleware: chain)
      fake_sidekiq = Module.new
      fake_sidekiq.define_singleton_method(:configure_server) { |&blk| config_blocks << blk }
      fake_sidekiq.define_singleton_method(:default_configuration) { fake_cfg }
      stub_const('Sidekiq', fake_sidekiq)

      50.times { expect(Monitorio::Sidekiq.middleware_registered?).to be(false) }
      expect(config_blocks).to be_empty
    end
  end

  describe 'Sidekiq integration without an ingest key' do
    def job_payload
      { 'class' => 'BillingWorker', 'queue' => 'critical', 'args' => [42], 'jid' => 'jid_123456', 'retry' => true }
    end

    def middleware
      Monitorio::Sidekiq::ServerMiddleware.new
    end

    let(:chain) do
      entry_class = Struct.new(:klass)
      Class.new do
        attr_reader :entries

        define_method(:initialize) { @entries = [] }
        define_method(:exists?) { |klass| @entries.any? { |entry| entry.klass == klass } }
        define_method(:remove) { |klass| @entries.reject! { |entry| entry.klass == klass } }
        define_method(:add) do |klass|
          remove(klass)
          @entries << entry_class.new(klass)
        end
      end.new
    end
    let(:ping_calls) { [] }

    before do
      server_chain = chain
      fake_config = double('SidekiqConfig')
      allow(fake_config).to receive(:server_middleware).and_yield(server_chain)
      fake_sidekiq = Module.new
      fake_sidekiq.define_singleton_method(:configure_server) { |&blk| blk.call(fake_config) }
      fake_sidekiq.define_singleton_method(:server_middleware) { server_chain }
      stub_const('Sidekiq', fake_sidekiq)

      calls = ping_calls
      allow_any_instance_of(Monitorio::Monitor).to receive(:ping) do |monitor, params|
        calls << [monitor.key, params[:state]]
        true
      end
      Monitorio.api_key = 'api_key_123'
      Monitorio.ingest_key = nil
    end

    def run_two_jobs(payload = job_payload)
      result = middleware.call(nil, payload, 'critical') { :ok }
      expect do
        middleware.call(nil, payload, 'critical') { raise RuntimeError, 'stripe down' }
      end.to raise_error(RuntimeError, 'stripe down')
      result
    end

    it 'sends pings and no events from the middleware that registered itself' do
      Monitorio::Sidekiq.install!
      expect(chain.entries.map(&:klass)).to eq([Monitorio::Sidekiq::ServerMiddleware])

      expect(run_two_jobs).to eq(:ok)

      expect(ping_calls).to eq(
        [%w[BillingWorker run], %w[BillingWorker complete], %w[BillingWorker run], %w[BillingWorker fail]]
      )
      expect(captured_events).to be_empty
    end

    it 'sends no pings with auto_discover_sidekiq = false, except for a worker with monitorio_enabled' do
      Monitorio.auto_discover_sidekiq = false
      Monitorio::Sidekiq.install!

      expect(run_two_jobs).to eq(:ok)
      expect(ping_calls).to be_empty

      run_two_jobs(job_payload.merge('class' => 'ReportWorker', 'monitorio_enabled' => true))
      expect(ping_calls).to eq(
        [%w[ReportWorker run], %w[ReportWorker complete], %w[ReportWorker run], %w[ReportWorker fail]]
      )
    end

    it 'sends no pings for a worker with monitorio_disabled' do
      Monitorio::Sidekiq.install!

      expect(run_two_jobs(job_payload.merge('monitorio_disabled' => true))).to eq(:ok)

      expect(ping_calls).to be_empty
    end

    it 'does not put the middleware in the chain with Monitorio::Sidekiq.auto_enable = false' do
      Monitorio::Sidekiq.auto_enable = false
      Monitorio::Sidekiq.install!

      expect(chain.entries).to be_empty
    end

    it 'sends no pings when the middleware of the sidekiq-cronitor gem is in the chain' do
      legacy = Class.new
      legacy_module = Module.new
      legacy_module.const_set(:ServerMiddleware, legacy)
      Sidekiq.const_set(:Cronitor, legacy_module)
      chain.add(legacy)
      Monitorio::Sidekiq.install!
      expect(chain.entries.map(&:klass)).to eq([legacy, Monitorio::Sidekiq::ServerMiddleware])

      expect(run_two_jobs).to eq(:ok)

      expect(ping_calls).to be_empty
    end

    it 'sends pings as soon as an ingest key is set' do
      Monitorio::Sidekiq.install!
      Monitorio.ingest_key = 'ing_test_integrations'

      middleware.call(nil, job_payload, 'critical') { :ok }

      expect(ping_calls).to eq([%w[BillingWorker run], %w[BillingWorker complete]])
    end

    it 'sends pings when the application adds the middleware itself' do
      Monitorio::Sidekiq.install!
      chain.add(Monitorio::Sidekiq::ServerMiddleware)

      middleware.call(nil, job_payload, 'critical') { :ok }
      expect do
        middleware.call(nil, job_payload, 'critical') { raise RuntimeError, 'stripe down' }
      end.to raise_error(RuntimeError, 'stripe down')

      expect(ping_calls).to eq(
        [%w[BillingWorker run], %w[BillingWorker complete], %w[BillingWorker run], %w[BillingWorker fail]]
      )
      expect(captured_events).to be_empty
    end

    it 'sends pings from a subclass that the application adds' do
      subclass = Class.new(Monitorio::Sidekiq::ServerMiddleware)
      Monitorio::Sidekiq.install!
      chain.add(subclass)

      subclass.new.call(nil, job_payload, 'critical') { :ok }

      expect(ping_calls).to eq([%w[BillingWorker run], %w[BillingWorker complete]])
    end
  end

  describe 'ActiveJob integration and Monitorio::ActiveJob concern' do
    let(:base_job_class) do
      Class.new do
        def self.around_perform(method_name)
          @around_callbacks ||= []
          @around_callbacks << method_name
        end

        def self.around_callbacks
          @around_callbacks ||= []
        end

        attr_reader :job_id, :provider_job_id, :queue_name, :executions, :enqueued_at, :arguments

        def initialize(*args, job_id: 'aj_1', provider_job_id: 'prov_1', queue_name: 'default', executions: 1)
          @arguments = args
          @job_id = job_id
          @provider_job_id = provider_job_id
          @queue_name = queue_name
          @executions = executions
          @enqueued_at = '2026-12-09T10:00:00Z'
        end

        def perform_now
          callbacks = self.class.around_callbacks
          runner = -> { perform(*arguments) }
          callbacks.reverse.each do |cb|
            inner = runner
            runner = -> { send(cb, &inner) }
          end
          runner.call
        end
      end
    end

    it 'adds the context refresh as the first perform callback of the job class' do
      calls = []
      job_class = Class.new do
        define_singleton_method(:set_callback) { |*args, **options| calls << [args, options] }
      end

      2.times { Monitorio::ActiveJob.install!(job_class) }

      expect(calls).to eq([[%i[perform around monitorio_refresh_active_job_context], { prepend: true }]])
    end

    it 'removes secrets from the message of the fail ping' do
      Monitorio.api_key = 'api_key_123'
      ping_calls = []
      allow_any_instance_of(Monitorio::Monitor).to receive(:ping) { |_m, params| ping_calls << params }
      Monitorio::ActiveJob.install!(base_job_class)
      job = Class.new(base_job_class) do
        def self.name
          'ExportJob'
        end

        include Monitorio::ActiveJob

        def perform
          raise 'upload to https://bucket:s3pass88@files.internal/x failed, token=tok_abc123'
        end
      end

      expect { job.new.perform_now }.to raise_error(RuntimeError, /s3pass88/)

      expect(ping_calls.map { |params| params[:state] }).to eq(%w[run fail])
      expect(ping_calls.last[:message]).to eq('upload to https://[Filtered]@files.internal/x failed, token=[Filtered]')
    end

    it 'supports Monitorio::ActiveJob concern pings, custom key, disabled flag, and monitor/series tags' do
      Monitorio.api_key = 'api_key_123'
      ping_calls = []
      allow_any_instance_of(Monitorio::Monitor).to receive(:ping) do |monitor, params|
        ping_calls << [monitor.key, params]
        true
      end

      Monitorio::ActiveJob.install!(base_job_class)

      monitored_job = Class.new(base_job_class) do
        def self.name
          'InvoiceJob'
        end

        include Monitorio::ActiveJob
        monitorio_key 'invoice-job'

        def perform(should_fail, _payload)
          raise RuntimeError, 'invoice failed' if should_fail

          :sent
        end
      end

      expect(monitored_job.monitorio_job_key).to eq('invoice-job')
      expect(monitored_job.cronitor_job_key).to eq('invoice-job')
      expect(monitored_job.monitorio_disabled?).to be(false)

      expect(monitored_job.new(false, { 'password' => 'secret' }).perform_now).to eq(:sent)
      expect(ping_calls.map { |k, p| [k, p[:state]] }).to eq([%w[invoice-job run], %w[invoice-job complete]])

      ping_calls.clear
      expect do
        monitored_job.new(true, { 'password' => 'secret' }).perform_now
      end.to raise_error(RuntimeError, 'invoice failed')

      expect(ping_calls.map { |k, p| [k, p[:state]] }).to eq([%w[invoice-job run], %w[invoice-job fail]])
      expect(captured_events.length).to eq(1)
      event = captured_events.first
      expect(event['transaction']).to eq('InvoiceJob')
      expect(event['exception']['values'].last['mechanism']).to eq('type' => 'active_job', 'handled' => false)
      expect(event['tags']).to include('cronitor.monitor' => 'invoice-job', 'job_id' => 'aj_1', 'queue' => 'default')
      expect(event['tags']['cronitor.series']).not_to be_nil
      expect(event['contexts']['active_job']).not_to have_key('arguments')
      expect(event['contexts']['active_job']['argument_types']).to eq(%w[TrueClass Hash(1)])

      disabled_job = Class.new(base_job_class) do
        def self.name
          'DisabledJob'
        end

        include Monitorio::ActiveJob
        monitorio_disabled true

        def perform
          raise StandardError, 'still captured'
        end
      end

      legacy_alias_job = Class.new(base_job_class) do
        include Monitorio::ActiveJob
        cronitor_key 'legacy-invoice-job'
        cronitor_disabled true
      end
      expect(legacy_alias_job.monitorio_job_key).to eq('legacy-invoice-job')
      expect(legacy_alias_job.monitorio_disabled?).to be(true)

      ping_calls.clear
      expect { disabled_job.new.perform_now }.to raise_error(StandardError, 'still captured')
      expect(ping_calls).to be_empty
      expect(captured_events.length).to eq(2)
      expect(captured_events.last['exception']['values'].last['mechanism']).to eq(
        'type' => 'active_job',
        'handled' => false
      )
      expect(captured_events.last['tags']).not_to have_key('cronitor.monitor')
    end

    it 'skips duplicate capture when running inside Monitorio::Sidekiq' do
      allow_any_instance_of(Monitorio::Monitor).to receive(:ping).and_return(true)
      Monitorio::ActiveJob.install!(base_job_class)

      plain_job = Class.new(base_job_class) do
        def self.name
          'SyncInventoryJob'
        end

        def perform
          raise RuntimeError, 'inventory boom'
        end
      end

      middleware = Monitorio::Sidekiq::ServerMiddleware.new
      payload = {
        'class' => 'ActiveJob::QueueAdapters::SidekiqAdapter::JobWrapper',
        'wrapped' => 'SyncInventoryJob',
        'jid' => 'jid_aj_1',
        'queue' => 'default',
        'args' => []
      }

      expect do
        middleware.call(nil, payload, 'default') { plain_job.new.perform_now }
      end.to raise_error(RuntimeError, 'inventory boom')

      expect(captured_events.length).to eq(1)
      expect(captured_events.first['transaction']).to eq('Sidekiq/SyncInventoryJob')
      expect(captured_events.first['exception']['values'].last['mechanism']).to eq(
        'type' => 'sidekiq',
        'handled' => false
      )
    end

    it 'still sends monitor pings when Monitorio::ActiveJob is included through another concern' do
      Monitorio.api_key = 'api_key_123'
      ping_calls = []
      allow_any_instance_of(Monitorio::Monitor).to receive(:ping) do |monitor, params|
        ping_calls << [monitor.key, params[:state]]
        true
      end

      wrapper_concern = Module.new do
        include Monitorio::ActiveJob
      end

      via_concern_job = Class.new(base_job_class) do
        def self.name
          'ViaConcernJob'
        end

        include wrapper_concern
        monitorio_key 'via-concern-key'

        def perform
          :ok
        end
      end

      expect(via_concern_job.new.perform_now).to eq(:ok)
      expect(ping_calls).to eq([%w[via-concern-key run], %w[via-concern-key complete]])
    end
  end

  describe 'Rake integration' do
    it 'captures task exceptions with rake mechanism, flushes, and avoids at_exit double capture' do
      app = Rake::Application.new
      allow(app).to receive(:top_level_tasks).and_return(['reports:daily'])
      allow(app).to receive(:trace)

      err = RuntimeError.new('rake failed')
      $stderr = StringIO.new
      begin
        app.display_error_message(err)
      ensure
        $stderr = STDERR
      end

      expect(captured_events.length).to eq(1)
      event = captured_events.first
      expect(event['transaction']).to eq('reports:daily')
      expect(event['tags']).to include('rake_task' => 'reports:daily')
      expect(event['exception']['values'].last['mechanism']).to eq('type' => 'rake', 'handled' => false)
      expect(flushed).not_to be_empty

      Monitorio::Capture.capture_atexit_exception(err)
      expect(captured_events.length).to eq(1)
    end
  end

  describe 'Rake transaction' do
    let(:rake_app) do
      app = Rake::Application.new
      allow(app).to receive(:trace)
      allow(app).to receive(:top_level_tasks).and_return(['setup', 'billing:charge[ada@example.com]'])
      app.define_task(Rake::Task, 'setup') { nil }
      app.define_task(Rake::Task, 'billing:charge', [:email]) { raise IOError, 'charge failed' }
      app.define_task(Rake::Task, 'billing:all') { app['billing:charge'].invoke('ada@example.com') }
      app
    end

    def report(error)
      original = $stderr
      $stderr = StringIO.new
      rake_app.display_error_message(error)
      captured_events.last
    ensure
      $stderr = original
    end

    def error_of
      yield
      nil
    rescue StandardError => e
      e
    end

    it 'is the name of the task that raised, without the arguments' do
      event = report(error_of { rake_app['billing:charge'].invoke('ada@example.com') })

      expect(event['transaction']).to eq('billing:charge')
      expect(event['tags']).to include('rake_task' => 'billing:charge')
    end

    it 'is the name of the innermost task when a task invokes another task' do
      event = report(error_of { rake_app['billing:all'].invoke })

      expect(event['transaction']).to eq('billing:charge')
    end

    it 'is the list of top-level tasks without arguments when no task raised' do
      event = report(RuntimeError.new('could not load the Rakefile'))

      expect(event['transaction']).to eq('setup billing:charge')
      expect(event['tags']).to include('rake_task' => 'setup billing:charge')
    end
  end

  describe 'exceptions that wrap an exception already sent' do
    def wrapped_view_error
      begin
        raise KeyError, 'missing price'
      rescue KeyError
        raise IOError, 'template error that wraps the KeyError'
      end
    rescue IOError => e
      e
    end

    it 'marks every exception of the cause chain as captured' do
      wrapper = wrapped_view_error
      Monitorio::Capture._capture_exception(wrapper, mechanism: 'rails', handled: false)

      expect(Monitorio::Capture.captured?(wrapper)).to be(true)
      expect(Monitorio::Capture.captured?(wrapper.cause)).to be(true)
    end

    it 'sends one event when Rails hands over the wrapper first and the unwrapped cause later' do
      wrapper = wrapped_view_error
      inner_app = lambda do |env|
        env['action_dispatch.exception'] = wrapper.cause
        [500, { 'content-type' => 'text/html' }, ['error page']]
      end
      interceptor = Monitorio::Rails::RescuedExceptionInterceptor.new(->(_env) { raise wrapper })
      show_exceptions = lambda do |env|
        interceptor.call(env)
      rescue IOError
        inner_app.call(env)
      end
      app = Monitorio::Rails::CaptureExceptions.new(show_exceptions)

      status, = app.call(Rack::MockRequest.env_for('/orders/1'))

      expect(status).to eq(500)
      expect(captured_events.length).to eq(1)
      expect(captured_events.first['exception']['values'].map { |v| v['type'] }).to eq(%w[KeyError IOError])
    end

    it 'sends the exception that a Rails wrapper exception wraps, once, whichever arrives first' do
      stub_const('ActionView::Template::Error', Class.new(StandardError))
      wrapper = begin
        begin
          raise KeyError, 'missing price'
        rescue KeyError
          raise ActionView::Template::Error, 'missing price'
        end
      rescue ActionView::Template::Error => e
        e
      end
      interceptor = Monitorio::Rails::RescuedExceptionInterceptor.new(->(_env) { raise wrapper })

      expect { interceptor.call(Rack::MockRequest.env_for('/orders/1')) }.to raise_error(wrapper.class)
      expect(captured_events.map { |event| event['exception']['values'].map { |v| v['type'] } }).to eq([['KeyError']])
      expect(Monitorio::Capture.captured?(wrapper)).to be(true)

      Monitorio::Rails::ErrorSubscriber.new.report(wrapper, handled: false, severity: :error, context: {})
      Monitorio::Rails::ErrorSubscriber.new.report(wrapper.cause, handled: false, severity: :error, context: {})
      expect { interceptor.call(Rack::MockRequest.env_for('/orders/1')) }.to raise_error(wrapper.class)
      expect(captured_events.length).to eq(1)
    end
  end

  describe 'Rails ErrorSubscriber' do
    it 'reports handled errors with severity and context, skips active_support noise, and respects opt-out' do
      subscriber = Monitorio::Rails::ErrorSubscriber.new
      err = StandardError.new('cache miss fallback')

      subscriber.report(err, handled: true, severity: :warning, context: { order_id: 7, token: 'xyz' },
                             source: 'billing')

      expect(captured_events.length).to eq(1)
      event = captured_events.first
      expect(event['level']).to eq('warning')
      expect(event['exception']['values'].last['mechanism']).to eq('type' => 'rails', 'handled' => true)
      expect(event['contexts']['rails.error']).to eq('order_id' => 7, 'token' => '[Filtered]')

      # Already captured exception is not double-captured
      subscriber.report(err, handled: false, severity: :error, context: {})
      expect(captured_events.length).to eq(1)

      # Cache store .active_support noise is skipped
      subscriber.report(StandardError.new('redis timeout'), handled: true, severity: :error, context: {},
                                                            source: 'redis_cache_store.active_support')
      expect(captured_events.length).to eq(1)

      # Opt-out disables reporting
      Monitorio.rails_error_subscriber = false
      subscriber.report(StandardError.new('ignored'), handled: true, severity: :error, context: {})
      expect(captured_events.length).to eq(1)
    end

    it 'excludes Sidekiq control-flow exceptions by name' do
      subscriber = Monitorio::Rails::ErrorSubscriber.new
      handled_cls = Class.new(StandardError)
      skip_cls = Class.new(StandardError)
      stub_const('Sidekiq::JobRetry::Handled', handled_cls)
      stub_const('Sidekiq::JobRetry::Skip', skip_cls)

      subscriber.report(handled_cls.new('retry'), handled: false, severity: :error, context: {}, source: 'job.sidekiq')
      subscriber.report(skip_cls.new('skip'), handled: false, severity: :error, context: {}, source: 'job.sidekiq')

      expect(captured_events).to be_empty
    end

    it 'unwraps only Rails wrapper_exceptions for 4xx exclusion and keeps real 500s with 4xx causes' do
      not_found_cls = Class.new(StandardError)
      gone_cls = Class.new(StandardError)
      payment_failed_cls = Class.new(StandardError)
      template_err_cls = Class.new(StandardError)
      stub_const('ActiveRecord::RecordNotFound', not_found_cls)
      stub_const('App::Gone', gone_cls)
      stub_const('App::PaymentFailed', payment_failed_cls)
      stub_const('ActionView::Template::Error', template_err_cls)

      # Without ActionDispatch::ExceptionWrapper, RecordNotFound is not excluded by default
      expect(Monitorio.excluded_exception?(not_found_cls.new('missing'))).to be(false)

      wrapper = Module.new do
        def self.status_code_for_exception(name)
          return 404 if name == 'ActiveRecord::RecordNotFound'
          return 410 if name == 'App::Gone'

          500
        end
      end
      stub_const('ActionDispatch::ExceptionWrapper', wrapper)

      wrap_error = lambda do |cause_cls, outer_cls|
        begin
          begin
            raise cause_cls, 'inner'
          rescue StandardError
            raise outer_cls, 'outer'
          end
        rescue StandardError => e
          e
        end
      end

      view_404 = wrap_error.call(not_found_cls, template_err_cls)
      wrapped_gone = wrap_error.call(gone_cls, payment_failed_cls)
      wrapped_notfound = wrap_error.call(not_found_cls, payment_failed_cls)

      expect(Monitorio.excluded_exception?(view_404, check_rails_status: true)).to be(true)
      expect(Monitorio.excluded_exception?(wrapped_gone, check_rails_status: true)).to be(false)
      expect(Monitorio.excluded_exception?(wrapped_notfound, check_rails_status: true)).to be(false)

      Monitorio.excluded_exceptions = Monitorio::DEFAULT_EXCLUDED_EXCEPTIONS + ['ActiveRecord::RecordNotFound']
      expect(Monitorio.excluded_exception?(wrapped_notfound, check_rails_status: true)).to be(false)
      expect(Monitorio.excluded_exception?(wrapped_notfound, check_rails_status: false)).to be(false)
      expect(Monitorio.excluded_exception?(not_found_cls.new('missing'), check_rails_status: false)).to be(true)

      subscriber = Monitorio::Rails::ErrorSubscriber.new
      subscriber.report(view_404, handled: false, severity: :error, context: {})
      expect(captured_events).to be_empty

      interceptor = Monitorio::Rails::RescuedExceptionInterceptor.new(->(_env) { raise view_404 })
      expect { interceptor.call({}) }.to raise_error(template_err_cls)
      expect(captured_events).to be_empty

      subscriber.report(wrapped_gone, handled: false, severity: :error, context: {})
      expect(captured_events.length).to eq(1)
      expect(captured_events.last['exception']['values'].last['type']).to eq('App::PaymentFailed')
    end
  end

  describe 'Logger breadcrumbs for long messages' do
    let(:app_logger) { Logger.new(StringIO.new) }
    let(:limit) { Monitorio::Scope::MAX_BREADCRUMB_MESSAGE_BYTES }

    def last_crumb_message
      Monitorio.capture_message('probe')
      captured_events.last['breadcrumbs']['values'].last['message']
    end

    it 'cuts the message near the breadcrumb limit before it scrubs' do
      scrubbed_bytes = nil
      allow(Monitorio::Filtering).to receive(:scrub_log_message).and_wrap_original do |original, text|
        scrubbed_bytes = text.bytesize
        original.call(text)
      end

      app_logger.info("API response: #{'row=1 name=ada ' * 100_000}")

      expect(scrubbed_bytes).to be_between(limit, limit + 2048)
      expect(last_crumb_message.bytesize).to eq(limit)
    end

    it 'still scrubs a secret that crosses the breadcrumb limit' do
      head = 'x' * (limit - 20)
      app_logger.info("#{head} https://deploy:s3cr3tpass@db.internal/app #{'y' * 50_000}")

      message = last_crumb_message
      expect(message).not_to include('deploy')
      expect(message).not_to include('s3cr3')
      expect(message.bytesize).to eq(limit)
    end

    it 'scrubs a message with multi-byte text and keeps the encoding valid' do
      app_logger.info("caf\u00e9 r\u00e9sum\u00e9 password=hunter2 \u65e5\u672c token: abc123 done")

      message = last_crumb_message
      expect(message).to eq("caf\u00e9 r\u00e9sum\u00e9 password=[Filtered] \u65e5\u672c token: [Filtered] done")
      expect(message.encoding).to eq(Encoding::UTF_8)
      expect(message).to be_valid_encoding
    end

    it 'scans key/value pairs in time linear in the message size' do
      pairs = Array.new(60_000) { |i| %("id":#{i},"name":"customer #{i}") }.join(',')
      text = "API response: {#{pairs}}"
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      scrubbed = Monitorio::Filtering.scrub_log_message(text)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      expect(scrubbed).to eq(text)
      expect(elapsed).to be < 5.0
    end
  end

  describe 'job arguments and request bodies' do
    let(:sidekiq_payload) do
      { 'class' => 'MailWorker', 'queue' => 'default', 'jid' => 'jid_1',
        'args' => ['ada@example.com', 7, { 'ssn' => '078-05-1120', 'plan' => 'pro' }, [1, 2, 3]] }
    end
    let(:job_class) do
      Class.new do
        def self.name
          'MailJob'
        end

        attr_reader :arguments, :job_id, :queue_name

        def initialize(*args)
          @arguments = args
          @job_id = 'aj_9'
          @queue_name = 'mailers'
        end

        def perform(*); end

        def perform_now
          raise 'mail failed'
        end
      end
    end

    def sidekiq_context
      allow_any_instance_of(Monitorio::Monitor).to receive(:ping).and_return(true)
      middleware = Monitorio::Sidekiq::ServerMiddleware.new
      expect { middleware.call(nil, sidekiq_payload, 'default') { raise 'smtp down' } }.to raise_error('smtp down')
      captured_events.last['contexts']['sidekiq']
    end

    def active_job_context
      Monitorio::ActiveJob.install!(job_class)
      expect { job_class.new('ada@example.com', 7, { 'plan' => 'pro' }, nil).perform_now }.to raise_error('mail failed')
      captured_events.last['contexts']['active_job']
    end

    def rack_request
      app = Monitorio::Rack::CaptureExceptions.new(->(env) { raise "boom #{env['rack.input'].read.bytesize}" })
      env = Rack::MockRequest.env_for('/signup', method: 'POST', 'CONTENT_TYPE' => 'application/json',
                                                 input: JSON.generate(email: 'ada@example.com', password: 'pw'))
      expect { app.call(env) }.to raise_error(RuntimeError, 'boom 43')
      captured_events.last['request']
    end

    it 'sends only the types of Sidekiq job arguments by default' do
      context = sidekiq_context

      expect(context).not_to have_key('args')
      expect(context['arg_types']).to eq(%w[String Integer Hash(2) Array(3)])
      expect(JSON.generate(captured_events.last['contexts'])).not_to include('ada@example.com', '078-05-1120')
    end

    it 'sends filtered Sidekiq job arguments with send_default_pii' do
      Monitorio.send_default_pii = true
      context = sidekiq_context

      expect(context).not_to have_key('arg_types')
      expect(context['args']).to eq(['ada@example.com', 7, { 'ssn' => '[Filtered]', 'plan' => 'pro' }, [1, 2, 3]])
    end

    it 'sends only the types of ActiveJob arguments by default' do
      context = active_job_context

      expect(context).not_to have_key('arguments')
      expect(context['argument_types']).to eq(%w[String Integer Hash(1) NilClass])
      expect(JSON.generate(captured_events.last['contexts'])).not_to include('ada@example.com')
    end

    it 'sends filtered ActiveJob arguments with send_default_pii' do
      Monitorio.send_default_pii = true
      context = active_job_context

      expect(context).not_to have_key('argument_types')
      expect(context['arguments']).to eq(['"ada@example.com"', '7', { 'plan' => 'pro' }.inspect, 'nil'])
    end

    it 'sends only the types of the arguments of a job object in a Rails error context by default' do
      job = job_class.new('ada@example.com', { 'plan' => 'pro' })
      summary = Monitorio::Filtering.filter_context({ 'job' => job })['job']

      expect(summary).to include('job_class' => 'MailJob', 'argument_types' => %w[String Hash(1)])
      expect(summary).not_to have_key('arguments')
    end

    it 'does not send the request body by default' do
      request = rack_request

      expect(request).not_to have_key('data')
      expect(request['headers']).to include('Content-Type' => 'application/json', 'Content-Length' => '43')
    end

    it 'sends the filtered request body with send_default_pii' do
      Monitorio.send_default_pii = true

      expect(rack_request['data']).to eq('email' => 'ada@example.com', 'password' => '[Filtered]')
    end

    it 'removes the hash of a Rails "Parameters:" log line by default' do
      Logger.new(StringIO.new).info('  Parameters: {"email"=>"ada@example.com", "page"=>"2"}')
      Monitorio.capture_message('probe')

      expect(captured_events.last['breadcrumbs']['values'].last['message']).to eq('Parameters: [Filtered]')
    end
  end

  describe 'Logger breadcrumbs with send_default_pii' do
    let(:app_logger) { Logger.new(StringIO.new) }

    def crumb_messages
      Monitorio.capture_message('probe')
      captured_events.last['breadcrumbs']['values'].map { |crumb| crumb['message'] }
    end

    def log_request_lines
      app_logger.info('Started GET "/login?token=tokenvalue987&page=2" for 203.0.113.9 at 2026-01-01 10:00:00 +0000')
      app_logger.info('  Parameters: {"password"=>"hunter2", "card"=>"4111 1111 1111 1111", "page"=>"2"}')
      app_logger.info('connect postgres://deploy:dbpass55@db.internal/app')
    end

    it 'removes secrets and keeps the client IP when send_default_pii is true' do
      Monitorio.send_default_pii = true
      log_request_lines

      text = crumb_messages.join("\n")
      expect(text).not_to match(/tokenvalue987|hunter2|4111 1111|dbpass55/)
      expect(text).to include('for 203.0.113.9 at', '"page"=>"2"', 'token=[Filtered]', '"password"=>[Filtered]')
    end

    it 'removes secrets and the client IP when send_default_pii is false' do
      log_request_lines

      text = crumb_messages.join("\n")
      expect(text).not_to match(/tokenvalue987|hunter2|4111 1111|dbpass55|203\.0\.113\.9/)
      expect(text).to include('for [Filtered] at', 'token=[Filtered]')
    end
  end

  describe 'query values without send_default_pii' do
    let(:app_logger) { Logger.new(StringIO.new) }

    def query
      'email=jane%40example.test&phone=%2B15550100&page=2&token=tokvalue1&flag&empty=&tags[]=a&tags[]=b'
    end

    def masked
      'email=[Filtered]&phone=[Filtered]&page=[Filtered]&token=[Filtered]&flag&empty=&tags[]=[Filtered]&tags[]=[Filtered]'
    end

    def values
      /jane|example\.test|15550100|tokvalue1|page=2|=a\b|=b\b/
    end

    it 'keeps the names and replaces every value of a query string' do
      expect(Monitorio::Filtering.filter_query_string(query)).to eq(masked)
      expect(Monitorio::Filtering.filter_path("/orders?#{query}")).to eq("/orders?#{masked}")
      expect(Monitorio::Filtering.filter_url("https://shop.example.com/orders?#{query}#frag"))
        .to eq("https://shop.example.com/orders?#{masked}")
      expect(Monitorio::Filtering.filter_query_string('flag')).to eq('flag')
      expect(Monitorio::Filtering.filter_query_string('')).to be_nil
    end

    it 'keeps the values with send_default_pii on, except those of sensitive names' do
      Monitorio.send_default_pii = true

      expect(Monitorio::Filtering.filter_query_string('email=jane%40example.test&page=2&token=tokvalue1&flag'))
        .to eq('email=jane@example.test&page=2&token=[Filtered]&flag')
    end

    it 'sends no query value of the request in request.query_string, a header URL or a Rails breadcrumb' do
      app = Monitorio::Rack::CaptureExceptions.new(lambda do |_env|
        app_logger.info(%(Started GET "/orders?#{query}" for 203.0.113.9 at 2026-01-01 10:00:00 +0000))
        Monitorio::Rails::Notifications.send(
          :record_event, 'process_action.action_controller', Time.now,
          { controller: 'OrdersController', action: 'index', status: 500, method: 'GET', path: "/orders?#{query}" }
        )
        raise 'query probe'
      end)
      env = Rack::MockRequest.env_for(
        "https://shop.example.com/orders?#{query}",
        'HTTP_REFERER' => "https://shop.example.com/search?#{query}", 'HTTP_X_ORIGINAL_URL' => "/orders?#{query}"
      )

      expect { app.call(env) }.to raise_error(RuntimeError, 'query probe')

      event = captured_events.first
      expect(JSON.generate(event.values_at('request', 'breadcrumbs', 'transaction', 'tags', 'extra'))).not_to match(values)
      expect(event['request']['query_string']).to eq(masked)
      expect(event['request']['url']).to eq('https://shop.example.com/orders')
      expect(event['request']['headers']['Referer']).to eq("https://shop.example.com/search?#{masked}")
      expect(event['request']['headers']['X-Original-Url']).to eq("/orders?#{masked}")
      expect(event['transaction']).to eq('/orders')
      crumbs = event['breadcrumbs']['values']
      expect(crumbs.first['message']).to eq(%(Started GET "/orders?#{masked}" for [Filtered] at 2026-01-01 10:00:00 +0000))
      expect(crumbs.last['data']['path']).to eq("/orders?#{masked}")
    end

    it 'records an outbound HTTP request without its query string, with both settings' do
      webmock = defined?(WebMock) && WebMock.respond_to?(:disable!)
      WebMock.disable! if webmock
      server = TCPServer.new('127.0.0.1', 0)
      responder = Thread.new do
        2.times do
          client = server.accept
          head = +''
          head << client.readpartial(4096) until head.include?("\r\n\r\n")
          client.write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
          client.close
        end
      end

      [false, true].each do |pii|
        Monitorio.send_default_pii = pii
        Monitorio::Scope.reset!
        Net::HTTP.start('127.0.0.1', server.addr[1]) do |http|
          http.request(Net::HTTP::Get.new('/v1/users?email=jane%40example.test&token=tokvalue1'))
        end
        Monitorio.capture_message('probe')

        crumb = captured_events.last['breadcrumbs']['values'].last
        expect(crumb['data']).to eq('method' => 'GET', 'url' => "http://127.0.0.1:#{server.addr[1]}/v1/users",
                                    'status_code' => 200)
      end
    ensure
      responder&.join(5)
      server&.close
      WebMock.enable! if webmock
    end

    it 'masks the query of a Started line in linear time' do
      hostile = ['Started GET "' * 8_000, %(Started GET "/x?#{'a=1&' * 25_000}), %(Started GET "/x?#{'?' * 100_000}" for 1.2.3.4),
                 "Started #{'A ' * 50_000}", "Started GET #{'"' * 100_000}"]
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      hostile.each { |text| Monitorio::Filtering.scrub_log_message(text, pii: false) }
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      expect(hostile.map(&:bytesize).min).to be >= 100_000
      expect(elapsed).to be < 5.0
    end
  end

  describe 'e-mail and IP addresses in log breadcrumbs' do
    let(:app_logger) { Logger.new(StringIO.new) }

    def crumb_messages
      Monitorio.capture_message('probe')
      captured_events.last['breadcrumbs']['values'].map { |crumb| crumb['message'] }
    end

    def mask(text)
      Monitorio::Filtering.scrub_log_message(text, pii: false)
    end

    it 'replaces e-mail and IP addresses of a log line when send_default_pii is false' do
      app_logger.info('Welcome mail sent to jane.doe+shop@mail.example.test from 203.0.113.9')
      app_logger.warn('Blocked 2001:db8::8a2e:370:7334 and fe80::1 after 3 tries, peer [::1]:3000')

      expect(crumb_messages).to eq(
        ['Welcome mail sent to [Filtered] from [Filtered]',
         'Blocked [Filtered] and [Filtered] after 3 tries, peer [[Filtered]]:3000']
      )
    end

    it 'keeps e-mail and IP addresses of a log line when send_default_pii is true' do
      Monitorio.send_default_pii = true
      app_logger.info('Welcome mail sent to jane.doe@mail.example.test from 203.0.113.9 and fe80::1')

      expect(crumb_messages).to eq(['Welcome mail sent to jane.doe@mail.example.test from 203.0.113.9 and fe80::1'])
    end

    it 'does not change exception values, message text, tags, extra or the user' do
      Monitorio.set_user(email: 'jane@mail.example.test', ip_address: '203.0.113.9')
      Monitorio.set_tag('peer', '203.0.113.9')
      Monitorio.capture_message('mail to jane@mail.example.test from 203.0.113.9', extra: { peer: 'fe80::1' })
      Monitorio.capture_exception(RuntimeError.new('no route to 203.0.113.9 for jane@mail.example.test'))

      message, error = captured_events.last(2)
      expect(message['message']['formatted']).to eq('mail to jane@mail.example.test from 203.0.113.9')
      expect(message['extra']).to eq('peer' => 'fe80::1')
      expect(message['tags']).to include('peer' => '203.0.113.9')
      expect(message['user']).to eq('email' => 'jane@mail.example.test', 'ip_address' => '203.0.113.9')
      expect(error['exception']['values'].first['value']).to eq('no route to 203.0.113.9 for jane@mail.example.test')
    end

    it 'replaces the address forms that the rule names' do
      expect(mask('a <jane@mail.example.test>, b mailto:joe_1@x.example.co.uk.')).to eq('a <[Filtered]>, b mailto:[Filtered].')
      expect(mask('ip=10.0.0.1, host 120.0.0.0. next 192.168.1.20:8080')).to eq('ip=[Filtered], host [Filtered]. next [Filtered]:8080')
      expect(mask('2001:0db8:85a3:0000:0000:8a2e:0370:7334 up')).to eq('[Filtered] up')
      expect(mask('from ::1 and (::1) and fe80::1%eth0')).to eq('from [Filtered] and ([Filtered]) and [Filtered]%eth0')
      expect(mask('mapped ::ffff:10.0.0.1 done')).not_to include('10.0.0.1')
      expect(mask('peer dead:beef::cafe')).to eq('peer [Filtered]')
    end

    it 'keeps text that only looks like an address' do
      kept = ['at 12:34:56 the job Foo::Bar ran', 'ActiveRecord::Base and Dead::Beef and ::Kernel', 'version 1.2.3 of v1.2.3.4',
              'user@ and @host and user@host alone', 'section 1.2.3.4.5', 'x::1x and a1::Bar and Monitorio::A1 and Dead::Beef::Cafe',
              'undefined method `name\' for nil:NilClass', '#<Order:0x00007f8a1c0e id: 12>', '12:34:56:78 and aa:bb:cc:dd:ee:ff']
      kept.each { |text| expect(mask(text)).to eq(text) }
    end

    it 'keeps the secret scrubber in front of the address rule' do
      expect(mask('GET https://jane:s3cretpw@db.example.test/x password=hunter2 for joe@mail.example.test'))
        .to eq('GET https://[Filtered]@db.example.test/x password=[Filtered] for [Filtered]')
    end

    it 'looks for addresses in linear time' do
      hostile = ['a' * 100_000, 'a.' * 50_000, 'a@' * 50_000, "a@#{'b' * 100_000}", "a@#{'b.' * 50_000}", '@' * 100_000,
                 '1.' * 50_000, '1.2.3.' * 17_000, '1' * 100_000, ':' * 100_000, 'a:' * 50_000, '1::' * 34_000,
                 "::#{'a:' * 50_000}", 'ab:cd::' * 15_000, "#{'a:b:c:d:e:f:1' * 7_700}x"]
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      hostile.each { |text| mask(text) }
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      expect(hostile.map(&:bytesize).min).to be >= 100_000
      expect(elapsed).to be < 5.0
    end
  end

  describe 'literals in the SQL text of a Rails breadcrumb' do
    def mask(sql)
      Monitorio::Filtering.mask_sql_literals(sql)
    end

    def sql_crumb(sql)
      Monitorio::Rails::Notifications.send(:record_event, 'sql.active_record', Time.now, { name: 'User Load', sql: sql })
      Monitorio.capture_message('probe')
      captured_events.last['breadcrumbs']['values'].last
    end

    it 'sends the SQL text with ? in place of string and numeric literals, with both settings' do
      sql = %q(SELECT "users".* FROM "users" WHERE email = 'jane@mail.example.test' AND age > 41 AND "users"."id" = $1 LIMIT 10)
      [false, true].each do |pii|
        Monitorio.send_default_pii = pii
        Monitorio::Scope.reset!

        expect(sql_crumb(sql)['data']).to eq(
          'name' => 'User Load',
          'sql' => 'SELECT "users".* FROM "users" WHERE email = ? AND age > ? AND "users"."id" = $1 LIMIT ?'
        )
      end
    end

    it 'keeps identifiers, keywords and placeholders' do
      kept = ['SELECT `users`.`id`, t1.col_2 FROM `users` AS t1 WHERE a = ? AND b = :name AND c = $12',
              'INSERT INTO "orders" ("user_id", "total") VALUES ($1, $2) RETURNING "id"',
              "UPDATE users2 SET x = y\nWHERE z IS NULL"]
      kept.each { |sql| expect(mask(sql)).to eq(sql) }
    end

    it 'replaces every form of a literal' do
      expect(mask("a = 'it''s' AND b = '' AND c = 'x'")).to eq('a = ? AND b = ? AND c = ?')
      expect(mask('a IN (1, 2.5, -3, 1e10, 0xFF) OFFSET 20')).to eq('a IN (?, ?, -?, ?, ?) OFFSET ?')
      expect(mask("a = 'multi\nline' AND d = '2026-01-01'::date")).to eq('a = ? AND d = ?::date')
      expect(mask("a = $$dollar 'quoted'$$ AND b = $tag$x $$ y$tag$ AND c = $1")).to eq('a = ? AND b = ? AND c = $1')
      expect(mask("a = E'x' AND b = N'y'")).to eq('a = E? AND b = N?')
      expect(mask('name = "Jane Doe" AND mail = "jane@mail.example.test"')).to eq('name = ? AND mail = ?')
    end

    it 'replaces a literal that does not end' do
      expect(mask("a = 1 AND b = 'cut in the mid")).to eq('a = ? AND b = ?')
      expect(mask('a = $$never closed')).to eq('a = ?')
      expect(mask("a = 'x' AND b = 'ends with a backslash\\")).to eq('a = ? AND b = ?')
    end

    it 'sends nothing after a literal with a backslash before a quote, which ends in a different place in each database' do
      mysql = "name = 'O\\'Brien' AND note = 'secretnote' AND id = 5"
      postgres = "path = 'C:\\' AND note = 'secretnote' AND id = 5"

      expect(mask(mysql)).to eq('name = ?')
      expect(mask(postgres)).to eq('path = ?')
      expect(mask("a = 'back\\\\slash' AND b = 2")).to eq('a = ? AND b = ?')
    end

    it 'cuts a long statement before it looks for literals' do
      crumb = sql_crumb("SELECT 1 FROM t WHERE a = '#{'x' * 5_000}secret-tail' AND b = 'secret-b'")

      expect(crumb['data']['sql']).to eq('SELECT ? FROM t WHERE a = ?')
    end

    it 'sends no SQL text that it cannot read' do
      expect(mask("a = '\xFF\xFE' AND b = 1".dup.force_encoding('UTF-8'))).not_to include("\xFF".dup.force_encoding('UTF-8'))
      expect(mask(nil)).to be_nil
    end

    it 'looks for literals in linear time' do
      hostile = ["'" * 100_000, "''" * 50_000, "'a" * 50_000, "\\'" * 50_000, "'\\" * 50_000, "'#{'\\' * 100_000}", '"' * 100_000,
                 '"a' * 50_000, '$' * 100_000, '$a$' * 34_000, '$$a' * 34_000, '1' * 100_000, '1.' * 50_000, '1e' * 50_000,
                 "'#{'a' * 100_000}", '`' * 100_000, "a'b\"c" * 20_000, "-- it's\n" * 12_500]
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      hostile.each { |text| mask(text) }
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      expect(hostile.map(&:bytesize).min).to be >= 100_000
      expect(elapsed).to be < 5.0
    end
  end

  describe 'secrets in the message of a fail ping of Monitorio.job' do
    let(:ping_calls) { [] }

    before do
      Monitorio.api_key = 'api_key_123'
      calls = ping_calls
      allow_any_instance_of(Monitorio::Monitor).to receive(:ping) { |_m, params| calls << params }
    end

    def fail_message(text)
      expect { Monitorio.job('nightly-export') { raise text } }.to raise_error(RuntimeError, text)
      expect(ping_calls.map { |params| params[:state] }).to eq(%w[run fail])
      ping_calls.last[:message]
    end

    it 'removes secrets and keeps the other text' do
      text = 'PG::ConnectionBad: postgres://app:dbpass55@db.internal/prod password=hunter2 ' \
             'Authorization: Bearer abcdef0123456789 for jane@mail.example.test from 203.0.113.9'

      message = fail_message(text)

      expect(message).not_to match(/dbpass55|hunter2|abcdef0123456789/)
      expect(message).to start_with('PG::ConnectionBad: postgres://[Filtered]@db.internal/prod password=[Filtered]')
      expect(message).to end_with('for jane@mail.example.test from 203.0.113.9')
    end

    it 'keeps the limit of 1600 characters and removes a secret that the cut goes through' do
      secret = 'Zx9' * 40
      text = "#{'a' * 3_000} password=#{secret}#{' tail' * 310}"

      message = fail_message(text)

      expect(text[-1600..-1]).to include('Zx9')
      expect(message.length).to be <= 1600
      expect(message).not_to include('Zx9')
      expect(message).to end_with(' tail tail')
    end
  end

  describe 'text with bytes that are not valid in its encoding' do
    let(:app_logger) { Logger.new(StringIO.new) }

    def broken(text)
      "bad \xFF byte #{text}".dup.force_encoding('UTF-8')
    end

    it 'removes secrets from a log line, an exception value and a message' do
      text = broken('password=hunter2 https://app:dbpass55@db.internal/x for jane@mail.example.test')
      Monitorio.capture_message(text)
      Monitorio.capture_exception(RuntimeError.new(text))

      message, error = captured_events.last(2)
      sent = [message['message']['formatted'], error['exception']['values'].first['value'],
              Monitorio::Filtering.scrub_ping_message(text), Monitorio::Filtering.scrub_log_message(text, pii: true),
              Monitorio::Filtering.scrub_log_message(text, pii: false)]
      sent.each do |value|
        expect(value).not_to match(/hunter2|dbpass55/)
        expect(value).to include('password=[Filtered] https://[Filtered]@db.internal/x')
      end
      expect(sent.last).not_to include('jane@')
    end

    it 'keeps a text of bytes as it was when it has no secret' do
      bytes = "caf\xC3\xA9 \xFF ok".b

      expect(Monitorio::Filtering.scrub_text(bytes)).to eq(bytes)
      expect(Monitorio::Filtering.scrub_text(broken('ok'))).to eq('bad � byte ok')
    end
  end

  describe 'one-time codes in a query string' do
    let(:app_logger) { Logger.new(StringIO.new) }

    it 'filters code, otp and pin as parameter names of a query string' do
      Monitorio.send_default_pii = true

      expect(Monitorio::Filtering.filter_query_string('code=oauthcode123&state=xyz&otp=654321&pin=9999&page=2'))
        .to eq('code=[Filtered]&state=xyz&otp=[Filtered]&pin=[Filtered]&page=2')
      expect(Monitorio::Filtering.filter_query_string('CODE=oauthcode123&oauth[code]=nested456'))
        .to eq('CODE=[Filtered]&oauth[code]=[Filtered]')
      expect(Monitorio::Filtering.filter_query_string('code=%ZZbroken&code=again'))
        .not_to match(/broken|again/)
      expect(Monitorio::Filtering.filter_path('/oauth/callback?code=oauthcode123&page=2'))
        .to eq('/oauth/callback?code=[Filtered]&page=2')
      expect(Monitorio::Filtering.filter_url('https://shop.example.com/cb?code=oauthcode123'))
        .to eq('https://shop.example.com/cb?code=[Filtered]')
    end

    it 'keeps parameters whose name only holds the word code' do
      Monitorio.send_default_pii = true

      expect(Monitorio::Filtering.filter_query_string('status_code=500&zip_code=10115&country_code=DE&codes=a'))
        .to eq('status_code=500&zip_code=10115&country_code=DE&codes=a')
    end

    it 'does not treat code as a sensitive key outside a query string' do
      expect(Monitorio::Filtering.sensitive_key?('code')).to be(false)
      expect(Monitorio::Filtering.filter_value({ 'code' => 'E42', 'error' => { 'code' => 500 } }))
        .to eq('code' => 'E42', 'error' => { 'code' => 500 })
    end

    it 'filters the code in request.query_string' do
      Monitorio.send_default_pii = true
      app = Monitorio::Rack::CaptureExceptions.new(->(_env) { raise 'callback failed' })
      env = Rack::MockRequest.env_for('https://shop.example.com/oauth/callback?code=oauthcode123&page=2')

      expect { app.call(env) }.to raise_error(RuntimeError, 'callback failed')

      expect(captured_events.first['request']['query_string']).to eq('code=[Filtered]&page=2')
    end

    it 'filters the code in the two Rails breadcrumbs of a request' do
      Monitorio.send_default_pii = true
      app_logger.info('Started GET "/oauth/callback?code=oauthcode123&page=2" for 203.0.113.9 at 2026-01-01 10:00:00 +0000')
      Monitorio::Rails::Notifications.send(
        :record_event, 'process_action.action_controller', Time.now,
        { controller: 'OauthController', action: 'callback', status: 500, method: 'GET',
          path: '/oauth/callback?code=oauthcode123&page=2' }
      )
      Monitorio.capture_message('probe')

      crumbs = captured_events.last['breadcrumbs']['values']
      expect(JSON.generate(crumbs)).not_to include('oauthcode123')
      expect(crumbs.first['message']).to start_with('Started GET "/oauth/callback?code=[Filtered]&page=2" for 203.0.113.9')
      expect(crumbs.last['data']['path']).to eq('/oauth/callback?code=[Filtered]&page=2')
    end
  end

  describe 'secrets in exception and message text' do
    let(:secret_text) do
      'import failed token=tokvalue123 Authorization: Bearer abc.def.ghi ' \
        'url https://dbuser:dbpass99@db.example.test/x card 5555555555554444 ' \
        'callback /cb?code=oauthcode123&page=2 for jane@example.test from 198.51.100.131'
    end
    let(:secrets) { /tokvalue123|abc\.def\.ghi|dbuser|dbpass99|5555555555554444|oauthcode123/ }

    it 'scrubs the value of an exception and of its cause' do
      error = begin
        begin
          raise ArgumentError, 'login failed password=hunter2'
        rescue ArgumentError
          raise secret_text
        end
      rescue RuntimeError => e
        e
      end

      Monitorio.capture_exception(error)

      cause, raised = captured_events.first['exception']['values']
      expect(cause['value']).to eq('login failed password=[Filtered]')
      expect(raised['value']).not_to match(secrets)
      expect(raised['value']).to eq(
        'import failed token=[Filtered] Authorization: [Filtered] ' \
        'url https://[Filtered]@db.example.test/x card [Filtered] ' \
        'callback /cb?code=[Filtered]&page=2 for jane@example.test from 198.51.100.131'
      )
      expect(error.message).to eq(secret_text)
    end

    it 'scrubs the text of a message' do
      Monitorio.capture_message(secret_text)

      formatted = captured_events.first['message']['formatted']
      expect(formatted).not_to match(secrets)
      expect(formatted).to start_with('import failed token=[Filtered] Authorization: [Filtered] url https://[Filtered]@')
      expect(formatted).to end_with('for jane@example.test from 198.51.100.131')
    end

    it 'scrubs with send_default_pii on, too' do
      Monitorio.send_default_pii = true

      Monitorio.capture_message(secret_text)
      Monitorio.capture_exception(RuntimeError.new(secret_text))

      expect(captured_events.first['message']['formatted']).not_to match(secrets)
      expect(captured_events.last['exception']['values'].last['value']).not_to match(secrets)
    end

    it 'removes a secret that crosses the length limit of the text' do
      limit = Monitorio::Capture::MAX_VALUE_LENGTH
      text = "#{'x' * (limit - 20)} https://deploy:s3cr3tpass@db.internal/app #{'y' * 50_000}"

      Monitorio.capture_message(text)
      Monitorio.capture_exception(RuntimeError.new(text))

      [captured_events.first['message']['formatted'],
       captured_events.last['exception']['values'].last['value']].each do |sent|
        expect(sent.length).to eq(limit)
        expect(sent).not_to match(/deploy|s3cr3/)
      end
    end

    it 'keeps text without a secret as it is' do
      Monitorio.capture_message('Order 42 failed: Author: Jane Doe, 3 items, pinned: true, at 12:34:56')

      expect(captured_events.first['message']['formatted'])
        .to eq('Order 42 failed: Author: Jane Doe, 3 items, pinned: true, at 12:34:56')
    end

    it 'scrubs 100 KB of hostile text in linear time' do
      hostile = [
        'a=' * 50_000, 'password=' * 11_000, "#{'https://' * 12_500}@", 'x://' * 25_000, '?a=&' * 25_000,
        '"k": ' * 20_000, ':k => ' * 17_000, '{[' * 50_000, '4' * 100_000, '4111 ' * 20_000, "token='#{'\\' * 99_000}",
        "#{'Bearer ' * 14_000}x", "secret: #{'{' * 100_000}", "api_key=#{'"' * 100_000}"
      ]
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      hostile.each do |text|
        Monitorio::Filtering.scrub_text(text)
        Monitorio.capture_message(text)
        Monitorio.capture_exception(RuntimeError.new(text))
      end
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      expect(hostile.map(&:bytesize).min).to be >= 98_000
      expect(captured_events.length).to eq(hostile.length * 2)
      expect(elapsed).to be < 5.0
    end
  end

  describe 'sensitive keys in tags, extra, contexts and breadcrumb data' do
    it 'filters values given to a capture call' do
      Monitorio.capture_message(
        'charge failed',
        tags: { auth_token: 'tag-secret-1', note: 'tag-note' },
        extra: { password: 'extra-secret-2', note: 'extra-note', nested: { api_key: 'extra-secret-3', depth: [{ secret: 'extra-secret-4', ok: 1 }] } },
        contexts: { billing: { secret: 'context-secret-5', plan: 'pro', card: { cvv: 'context-secret-6' } } }
      )

      event = captured_events.first
      expect(JSON.generate(event)).not_to match(/(tag|extra|context)-secret-\d/)
      expect(event['tags']).to include('auth_token' => '[Filtered]', 'note' => 'tag-note')
      expect(event['extra']).to eq(
        'password' => '[Filtered]', 'note' => 'extra-note',
        'nested' => { 'api_key' => '[Filtered]', 'depth' => [{ 'secret' => '[Filtered]', 'ok' => 1 }] }
      )
      expect(event['contexts']['billing']).to eq('secret' => '[Filtered]', 'plan' => 'pro', 'card' => '[Filtered]')
      expect(event['contexts']).to include('os', 'runtime')
    end

    it 'filters values set on the scope and breadcrumb data' do
      Monitorio.with_scope do |scope|
        scope.set_tag('session_token', 'tag-secret-1')
        scope.set_extra('credentials', { user: 'u', pass: 'extra-secret-2' })
        scope.set_context('gateway', { api_key: 'context-secret-3', region: 'eu' })
        scope.add_breadcrumb('charge', category: 'payment',
                                       data: { password: 'crumb-secret-4', amount: 12, card: { number: 'crumb-secret-5' } })
        Monitorio.capture_exception(RuntimeError.new('charge failed'))
      end

      event = captured_events.first
      expect(JSON.generate(event)).not_to match(/(tag|extra|context|crumb)-secret-\d/)
      expect(event['tags']).to include('session_token' => '[Filtered]')
      expect(event['extra']).to eq('credentials' => '[Filtered]')
      expect(event['contexts']['gateway']).to eq('api_key' => '[Filtered]', 'region' => 'eu')
      expect(event['breadcrumbs']['values'].first['data']).to eq('password' => '[Filtered]', 'amount' => 12, 'card' => '[Filtered]')
      expect(event['breadcrumbs']['values'].first['message']).to eq('charge')
    end

    it 'keeps the keys that the SDK sets itself and values of other types' do
      Monitorio.add_breadcrumb(nil, type: 'http', category: 'net.http',
                                    data: { method: 'GET', url: 'https://api.example.test/v1', status_code: 200 })
      started = Time.at(0).utc

      Monitorio.capture_message('kept', tags: { queue: 'default', code: 'E42' },
                                        extra: { started: started, count: 3, ratio: 0.5, list: [1, 'two', nil], on: true })

      event = captured_events.first
      expect(event['tags']).to include('queue' => 'default', 'code' => 'E42')
      expect(event['extra']).to eq('started' => started, 'count' => 3, 'ratio' => 0.5, 'list' => [1, 'two', nil], 'on' => true)
      expect(event['breadcrumbs']['values'].first['data'])
        .to eq('method' => 'GET', 'url' => 'https://api.example.test/v1', 'status_code' => 200)
    end

    it 'does not change the user that the application sets' do
      Monitorio.capture_message('user kept', user: { id: 7, token_hint: 'abc' })

      expect(captured_events.first['user']).to eq('id' => 7, 'token_hint' => 'abc')
    end

    it 'handles extra that holds itself' do
      loop_hash = { name: 'outer', password: 'extra-secret-1' }
      loop_hash[:self] = loop_hash

      expect(Monitorio.capture_message('cyclic', extra: { loop: loop_hash })).to be_a(String)
      expect(JSON.generate(Monitorio::Ingest.send(:json_safe, captured_events.first['extra']))).not_to include('extra-secret-1')
    end
  end

  describe 'URLs in request headers' do
    def sent_headers(headers)
      app = Monitorio::Rack::CaptureExceptions.new(->(_env) { raise 'header probe' })
      env = Rack::MockRequest.env_for('https://shop.example.com/orders', headers)
      expect { app.call(env) }.to raise_error(RuntimeError, 'header probe')
      captured_events.last['request']['headers']
    end

    before { Monitorio.send_default_pii = true }

    it 'filters an absolute URL in any header: userinfo, sensitive query values and the fragment' do
      headers = sent_headers(
        'HTTP_X_ORIGINAL_URL' => 'https://deploy:urlpass1@shop.example.com/cb?token=urltoken2&page=2#access_token=fragtoken3',
        'HTTP_REFERER' => 'https://deploy:urlpass4@ref.example.com/p?api_key=urltoken5&q=shoes#frag6',
        'HTTP_ORIGIN' => 'https://shop.example.com',
        'HTTP_X_CALLBACK' => 'next=https://deploy:urlpass7@cb.example.com/done?token=urltoken8'
      )

      expect(JSON.generate(headers)).not_to match(/urlpass\d|urltoken\d|fragtoken\d|frag6|deploy/)
      expect(headers['X-Original-Url']).to eq('https://shop.example.com/cb?token=[Filtered]&page=2')
      expect(headers['Referer']).to eq('https://ref.example.com/p?api_key=[Filtered]&q=shoes')
      expect(headers['Origin']).to eq('https://shop.example.com')
      expect(headers['X-Callback']).to start_with('next=https://cb.example.com/done?token=[Filtered]')
    end

    it 'filters a path with a query in a header such as X-Rewrite-Url' do
      headers = sent_headers(
        'HTTP_X_REWRITE_URL' => '/cb?token=urltoken1&page=2',
        'HTTP_X_FORWARDED_URI' => '/oauth/callback?code=urltoken2&state=xyz#frag3',
        'HTTP_X_ORIGINAL_URL' => '/reset?password=urltoken4'
      )

      expect(JSON.generate(headers)).not_to match(/urltoken\d|frag3/)
      expect(headers['X-Rewrite-Url']).to eq('/cb?token=[Filtered]&page=2')
      expect(headers['X-Forwarded-Uri']).to eq('/oauth/callback?code=[Filtered]&state=xyz')
      expect(headers['X-Original-Url']).to eq('/reset?password=[Filtered]')
    end

    it 'keeps header values that are not URLs' do
      values = {
        'HTTP_ACCEPT' => 'text/html,application/xhtml+xml;q=0.9,*/*;q=0.8',
        'HTTP_USER_AGENT' => 'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 #1',
        'HTTP_X_QUESTION' => 'is this ok? yes#1',
        'HTTP_X_PATH' => '/orders/42'
      }

      headers = sent_headers(values.dup)

      expect(headers.values_at('Accept', 'User-Agent', 'X-Question', 'X-Path')).to eq(values.values)
    end
  end

  describe 'sensitive keys in structured data' do
    def filtered_keys(keys)
      keys.select { |key| Monitorio::Filtering.sensitive_key?(key) }
    end

    it 'keeps ordinary keys that only start with a sensitive word' do
      ordinary = %w[author authors author_id authorName passenger passenger_count passed pinned
                    pinterest_url cards cardinality salted crypto_currency authentication_method otpauth_url]

      expect(filtered_keys(ordinary)).to eq([])
      expect(Monitorio::Filtering.filter_value({ 'post' => { 'author' => 'Ada', 'pinned' => true, 'cards' => [1, 2] } }))
        .to eq('post' => { 'author' => 'Ada', 'pinned' => true, 'cards' => [1, 2] })
    end

    it 'checks the patterns one time for each key' do
      expect(Monitorio::LocalVariables).to receive(:sensitive_name?).with('X-Spec-Trace-Id').once.and_call_original
      expect(Monitorio::LocalVariables).to receive(:sensitive_name?).with('X-Spec-Pin').once.and_call_original

      answers = Array.new(3) { %w[X-Spec-Trace-Id X-Spec-Pin].map { |key| Monitorio::Filtering.sensitive_key?(key) } }

      expect(answers).to eq([[false, true]] * 3)
    end

    it 'keeps separate answers for keys in structured data and keys in text' do
      expect(Monitorio::Filtering.sensitive_key?('pass')).to be(true)
      expect(Monitorio::Filtering.sensitive_key?('pass', free_text: true)).to be(false)
      expect(Monitorio::Filtering.sensitive_key?('pass')).to be(true)
    end

    it 'still filters keys that have a sensitive word as a complete segment' do
      sensitive = %w[auth user_auth authToken pin pinCode user-pin card card_cvv cardNumber cvv cvv2 cvc ssn user.ssn iban
                     jwt dsn pwd pass user_pass otp totp salt password_salt crypt certificate password api_key
                     authorization X-Auth-Token]

      expect(filtered_keys(sensitive)).to eq(sensitive)
    end
  end

  describe 'Filtering scrubbing and context serialization' do
    it 'scrubs log lines idempotently without over-filtering prose, filters Bearer tokens, and keeps context objects readable' do
      require 'bigdecimal'

      expect(Monitorio::Filtering.scrub_log_message('Login attempt password: hunter2 for user 5'))
        .to eq('Login attempt password: [Filtered] for user 5')
      expect(Monitorio::Filtering.scrub_log_message('Login attempt password: [Filtered] for user 5'))
        .to eq('Login attempt password: [Filtered] for user 5')
      expect(Monitorio::Filtering.scrub_log_message('Parameters: {"password" => "[FILTERED]", "author" => "Jane"}',
                                                    pii: true))
        .to eq('Parameters: {"password" => [Filtered], "author" => "Jane"}')
      expect(Monitorio::Filtering.scrub_log_message('upstream call Authorization: Bearer abc.def.ghi'))
        .to eq('upstream call Authorization: [Filtered]')
      expect(Monitorio::Filtering.scrub_log_message('Author: Jane Doe, Tests passed: 12, cardinality=5, pinned: true'))
        .to eq('Author: Jane Doe, Tests passed: 12, cardinality=5, pinned: true')

      ctx = Monitorio::Filtering.filter_context({ amount: BigDecimal('12.50'), range: (1..5), secret: 's3cr3t' })
      expect(ctx['amount']).to eq(BigDecimal('12.50').inspect)
      expect(ctx['range']).to eq('1..5')
      expect(ctx['secret']).to eq('[Filtered]')
    end
  end
end
