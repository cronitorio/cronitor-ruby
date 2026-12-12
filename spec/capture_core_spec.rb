# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'rbconfig'
require 'stringio'
require 'tmpdir'

RSpec.describe 'Monitorio core error capture' do
  let(:captured_events) { [] }
  let(:stub_transport) do
    events = captured_events
    Class.new do
      define_method(:submit_event) do |event|
        events << event
        true
      end

      define_method(:flush) do |timeout: 2.0| # rubocop:disable Lint/UnusedMethodArgument
        true
      end
    end.new
  end

  around do |example|
    saved = {
      ingest_key: Monitorio.ingest_key,
      ingest_url: Monitorio.ingest_url,
      release: Monitorio.release,
      environment: Monitorio.environment,
      capture_exceptions: Monitorio.capture_exceptions,
      project_root: Monitorio.project_root,
      max_breadcrumbs: Monitorio.max_breadcrumbs,
      breadcrumbs_logger: Monitorio.breadcrumbs_logger,
      include_local_variables: Monitorio.include_local_variables,
      logger: Monitorio.logger
    }
    previous_transport = Monitorio::Ingest.set_transport(stub_transport)
    Monitorio::Scope.reset!
    Monitorio.logger = Logger.new(StringIO.new)
    Monitorio.ingest_key = 'ing_test_core'
    Monitorio.include_local_variables = true
    Monitorio.breadcrumbs_logger = %i[logger http]
    Monitorio.max_breadcrumbs = 100
    Monitorio.project_root = File.expand_path('..', __dir__)

    example.run
  ensure
    Monitorio::Scope.reset!
    Monitorio::Ingest.set_transport(previous_transport)
    saved.each { |k, v| Monitorio.public_send("#{k}=", v) }
    Monitorio.before_send = nil if Monitorio.respond_to?(:before_send=)
  end

  describe 'scope isolation' do
    it 'isolates set_user and set_tag inside with_scope and restores after the block' do
      Monitorio.set_tag(:global_tag, 'yes')

      Monitorio.with_scope do
        Monitorio.set_user(id: 'usr_42', email: 'jane@example.com')
        Monitorio.set_tag(:request_id, 'req_123')
        Monitorio.capture_message('inside scope')
      end

      Monitorio.capture_message('after scope')

      expect(captured_events.length).to eq(2)

      inside, after = captured_events
      expect(inside['user']).to eq('id' => 'usr_42', 'email' => 'jane@example.com')
      expect(inside['tags']).to include('global_tag' => 'yes', 'request_id' => 'req_123')

      expect(after).not_to have_key('user')
      expect(after['tags']).to include('global_tag' => 'yes')
      expect(after['tags']).not_to have_key('request_id')
    end

    it 'propagates the isolated scope to threads started inside with_scope on Ruby >= 3.2' do
      skip 'Fiber storage requires Ruby >= 3.2' unless Monitorio::Scope::USE_FIBER_STORAGE

      Monitorio.with_scope do
        Monitorio.set_user(id: 'usr_thread')
        Monitorio.set_tag(:job_id, 'job_99')

        Thread.new do
          Monitorio.capture_message('from worker thread')
        end.join
      end

      expect(captured_events.length).to eq(1)
      event = captured_events.first
      expect(event['user']).to eq('id' => 'usr_thread')
      expect(event['tags']).to include('job_id' => 'job_99')
    end

    it 'stops carrying an isolated scope on a spawned thread after with_scope exits' do
      skip 'Fiber storage requires Ruby >= 3.2' unless Monitorio::Scope::USE_FIBER_STORAGE

      jobs = Queue.new
      done = Queue.new
      worker = nil

      Monitorio.with_scope do
        Monitorio.set_user(id: 'usr_a')
        Monitorio.set_tag(:request_id, 'req_a')
        worker = Thread.new do
          while (task = jobs.pop)
            task.call
          end
        end
      end

      isolated_after = :unset
      jobs << lambda do
        isolated_after = Monitorio::Scope.isolated
        Monitorio.capture_message('after with_scope')
        done << true
      end
      done.pop
      jobs << nil
      worker.join

      expect(isolated_after).to be_nil
      expect(captured_events.length).to eq(1)
      event = captured_events.first
      expect(event).not_to have_key('user')
      expect(event['tags']).not_to have_key('request_id')
    end

    it 'isolates interleaved fibers on the same thread on Ruby < 3.2' do
      skip 'Fiber storage handles fiber isolation on Ruby >= 3.2' if Monitorio::Scope::USE_FIBER_STORAGE

      make_request = lambda do |name|
        Fiber.new do
          Monitorio.with_scope do
            Monitorio.set_user(id: name)
            Monitorio.set_tag(:request, name)
            Fiber.yield
            Monitorio.capture_message("done #{name}")
          end
        end
      end

      fiber_a = make_request.call('A')
      fiber_b = make_request.call('B')
      fiber_a.resume
      fiber_b.resume
      fiber_a.resume
      fiber_b.resume
      Monitorio.capture_message('after both')

      expect(captured_events.length).to eq(3)
      event_a, event_b, event_after = captured_events
      expect(event_a['user']).to eq('id' => 'A')
      expect(event_a['tags']['request']).to eq('A')
      expect(event_b['user']).to eq('id' => 'B')
      expect(event_b['tags']['request']).to eq('B')
      expect(event_after).not_to have_key('user')
      expect(event_after['tags']).not_to have_key('request')
    end
  end

  describe 'scope of Monitorio.job' do
    before do
      allow_any_instance_of(Monitorio::Monitor).to receive(:ping).and_return(true)
    end

    it 'keeps the user, tags and breadcrumbs of one job out of the next job and of later events' do
      expect do
        Monitorio.job('job-one') do
          Monitorio.set_user(id: 'user-of-job-one')
          Monitorio.set_tag(:who, 'job-one')
          Monitorio.set_extra(:order, 'order-of-job-one')
          Monitorio.set_context('billing', plan: 'plan-of-job-one')
          Monitorio.add_breadcrumb('step of job one')
          raise 'job one failed'
        end
      end.to raise_error(RuntimeError, 'job one failed')
      expect { Monitorio.job('job-two') { raise 'job two failed' } }.to raise_error(RuntimeError, 'job two failed')
      Monitorio.capture_message('after both jobs')

      expect(captured_events.length).to eq(3)
      first, second, after = captured_events
      expect(first['user']).to eq('id' => 'user-of-job-one')
      expect(first['tags']).to include('who' => 'job-one', 'cronitor.monitor' => 'job-one')
      expect(first['breadcrumbs']['values'].map { |crumb| crumb['message'] }).to eq(['step of job one'])

      [second, after].each do |event|
        expect(event).not_to have_key('user')
        expect(event['tags']).not_to have_key('who')
        expect(event['extra']).not_to have_key('order')
        expect(event['contexts']).not_to have_key('billing')
        expect(event).not_to have_key('breadcrumbs')
      end
      expect(second['tags']['cronitor.monitor']).to eq('job-two')
    end

    it 'keeps what a job that succeeds put on the scope out of later events' do
      expect(Monitorio.job('job-ok') { Monitorio.set_tag(:who, 'job-ok') && 42 }).to eq(42)
      Monitorio.capture_message('after the job')

      expect(captured_events.last['tags']).not_to have_key('who')
      expect(Monitorio::Scope.isolated).to be_nil
    end

    it 'opens no scope when no ingest key is set' do
      Monitorio.ingest_key = nil

      inside = :unset
      Monitorio.job('job-without-key') { inside = Monitorio::Scope.isolated }

      expect(inside).to be_nil
    end

    it 'gives a job the data of the scope that is open around it' do
      Monitorio.set_tag(:region, 'eu')

      Monitorio.with_scope do
        Monitorio.set_tag(:batch, 'nightly')
        Monitorio.job('job-in-scope') { Monitorio.capture_message('inside the job') }
        Monitorio.capture_message('after the job, inside the scope')
      end

      inside, after = captured_events
      expect(inside['tags']).to include('region' => 'eu', 'batch' => 'nightly', 'cronitor.monitor' => 'job-in-scope')
      expect(after['tags']).to include('region' => 'eu', 'batch' => 'nightly')
      expect(after['tags']).not_to have_key('cronitor.monitor')
    end
  end

  describe 'hostile values on a scope object' do
    let(:hostile) do
      Class.new do
        def to_s
          raise 'no to_s'
        end

        def inspect
          raise 'no inspect'
        end
      end.new
    end

    it 'does not raise into the host when to_s of a name, key or message raises' do
      bad = hostile

      expect do
        Monitorio.with_scope do |scope|
          scope.transaction = 'orders#show'
          scope.transaction = bad
          scope.set_user(bad => 1)
          scope.set_tag(bad, 1)
          scope.set_tags(bad => 1)
          scope.set_context(bad, {})
          scope.set_context('order', bad => 1)
          scope.set_extra(bad, 1)
          scope.set_extras(bad => 1)
          scope.add_breadcrumb(bad)
          scope.add_breadcrumb('charge', category: bad)
          scope.add_breadcrumb('charge', data: { bad => 1 })
          scope.set_tag('kept', 'yes')
          Monitorio.capture_message('sent with the valid scope data')
        end
      end.not_to raise_error

      expect(captured_events.length).to eq(1)
      expect(captured_events.first['transaction']).to eq('orders#show')
      expect(captured_events.first['tags']).to include('kept' => 'yes')
    end
  end

  describe 'values that overflow the stack' do
    let(:overflowing) do
      Class.new do
        def to_s
          raise SystemStackError, 'stack level too deep'
        end

        def inspect
          raise SystemStackError, 'stack level too deep'
        end
      end.new
    end

    it 'sends the event with a placeholder for an extra, context or user value' do
      bad = overflowing

      event_id = nil
      expect do
        event_id = Monitorio.capture_message('deep extra', extra: { deep: bad, kept: 'yes' },
                                                           contexts: { order: { deep: bad } }, user: { id: bad })
      end.not_to raise_error

      expect(event_id).to be_a(String)
      payload = JSON.parse(Monitorio::Ingest.event_bytes(captured_events.first))
      expect(payload['extra']).to include('kept' => 'yes')
      expect(payload['extra']['deep']).to start_with('<unrepresentable')
      expect(payload['contexts']['order']['deep']).to start_with('<unrepresentable')
      expect(payload['user']['id']).to start_with('<unrepresentable')
    end

    it 'does not raise from a capture call for a tag, fingerprint or message' do
      bad = overflowing

      expect do
        Monitorio.capture_message('deep tag', tags: { deep: bad, kept: 'yes' }, fingerprint: [bad])
        Monitorio.capture_message(bad)
        Monitorio.capture_exception(RuntimeError.new('deep tag'), tags: { deep: bad })
      end.not_to raise_error

      expect(captured_events.length).to eq(3)
      expect(captured_events.first['tags']).to include('kept' => 'yes')
      expect(captured_events.first['tags']['deep']).to start_with('<unrepresentable')
    end

    it 'does not raise from add_breadcrumb' do
      bad = overflowing

      expect do
        Monitorio.add_breadcrumb(bad)
        Monitorio.add_breadcrumb('charge', data: { deep: bad })
        Monitorio.add_breadcrumb('kept')
        Monitorio.capture_message('after the breadcrumbs')
      end.not_to raise_error

      expect(captured_events.first['breadcrumbs']['values'].map { |crumb| crumb['message'] }).to include('kept')
    end

    it 'does not raise for an array nested 20,000 deep in extra' do
      script = <<~RUBY
        require 'monitorio'
        Monitorio.logger = nil
        Monitorio.ingest_key = '#{'0' * 32}'
        sent = []
        transport = Object.new
        transport.define_singleton_method(:submit_event) { |event| sent << Monitorio::Ingest.event_bytes(event); true }
        transport.define_singleton_method(:flush) { |timeout: 2.0| true }
        Monitorio::Ingest.set_transport(transport)
        deep = []
        20_000.times { deep = [deep] }
        id = Monitorio.capture_message('deep extra', extra: { deep: deep })
        # with the key filter of the integrations loaded, that filter cuts the value first
        cut = defined?(Monitorio::Filtering) ? '["[Filtered]"]' : 'unrepresentable Array'
        print [id.class, sent.length, sent.first.to_s.include?(cut)].inspect
      RUBY
      out, status = Open3.capture2e(RbConfig.ruby, '-I', File.expand_path('../lib', __dir__), '-e', script)

      expect(status).to be_success, out
      expect(out).to eq('[String, 1, true]')
    end

    # Ruby 2.7 and 3.0 end the process when inspect overflows the stack: no rescue catches that error.
    it 'does not end the process for a hash nested 20,000 deep as message, tag, breadcrumb or extra' do
      script = <<~RUBY
        require 'monitorio'
        Monitorio.logger = nil
        Monitorio.ingest_key = '#{'0' * 32}'
        sent = []
        transport = Object.new
        transport.define_singleton_method(:submit_event) { |event| sent << Monitorio::Ingest.event_bytes(event); true }
        transport.define_singleton_method(:flush) { |timeout: 2.0| true }
        Monitorio::Ingest.set_transport(transport)
        deep = {}
        20_000.times { deep = { 'a' => deep } }
        Monitorio.add_breadcrumb(deep)
        Monitorio.add_breadcrumb('charge', data: { deep: [deep] })
        Monitorio.set_tag('deep', deep)
        Monitorio.capture_message(deep, extra: { deep: deep })
        Monitorio.capture_exception(RuntimeError.new('deep'), extra: { list: [deep] }, fingerprint: [deep])
        cycle = [1]
        cycle << cycle
        Monitorio.capture_message('cycle', extra: { cycle: cycle })
        # with the key filter of the integrations loaded, that filter ends the cycle first
        cut = defined?(Monitorio::Filtering) ? '[1,"[Filtered]"]' : '[1, [...]]'
        print [sent.length, sent.last.to_s.include?(cut)].inspect
      RUBY
      out, status = Open3.capture2e(RbConfig.ruby, '-I', File.expand_path('../lib', __dir__), '-e', script)

      expect(status).to be_success, out
      expect(out).to eq('[3, true]')
    end
  end

  describe 'before_send' do
    let(:log) { StringIO.new }

    before { Monitorio.logger = Logger.new(log) }

    it 'sends the event that the hook returns' do
      Monitorio.before_send = lambda do |event, _hint|
        event['extra'].delete('card_holder')
        event['tags']['checked'] = 'yes'
        event
      end

      event_id = Monitorio.capture_message('charge failed', extra: { card_holder: 'A. Customer', order: 7 })

      expect(captured_events.length).to eq(1)
      expect(captured_events.first['extra']).to eq('order' => 7)
      expect(captured_events.first['tags']).to include('checked' => 'yes')
      expect(event_id).to eq(captured_events.first['event_id'])
    end

    it 'sends a new Hash that the hook returns, with the event id' do
      Monitorio.before_send = ->(_event, _hint) { { 'message' => { 'formatted' => 'replaced' } } }

      event_id = Monitorio.capture_message('original')

      expect(captured_events.first['message']).to eq('formatted' => 'replaced')
      expect(captured_events.first['event_id']).to eq(event_id)
      expect(event_id).to match(/\A[0-9a-f]{32}\z/)
    end

    it 'drops the event when the hook returns nil' do
      Monitorio.before_send = ->(event, _hint) { event['level'] == 'debug' ? nil : event }

      expect(Monitorio.capture_message('noise', level: 'debug')).to be_nil
      expect(Monitorio.capture_exception(RuntimeError.new('kept'))).to be_a(String)

      expect(captured_events.length).to eq(1)
      expect(captured_events.first['exception']['values'].last['value']).to eq('kept')
      expect(log.string).to eq('')
    end

    it 'drops the event with one warning when the hook raises, and does not raise' do
      Monitorio.before_send = ->(_event, _hint) { raise ArgumentError, 'bug in the hook' }

      result = :unset
      expect { result = Monitorio.capture_exception(RuntimeError.new('not scrubbed')) }.not_to raise_error
      expect { Monitorio.capture_message('not scrubbed') }.not_to raise_error

      expect(result).to be_nil
      expect(captured_events).to be_empty
      expect(log.string.lines.length).to eq(2)
      expect(log.string.lines.first).to include('WARN', 'before_send', 'dropped', 'ArgumentError', 'bug in the hook')
    end

    it 'drops the event when the hook overflows the stack' do
      Monitorio.before_send = ->(_event, _hint) { raise SystemStackError, 'stack level too deep' }

      expect { Monitorio.capture_message('not scrubbed') }.not_to raise_error
      expect(captured_events).to be_empty
    end

    it 'drops the event with a warning when the hook returns something that is not a Hash' do
      Monitorio.before_send = ->(event, _hint) { event['extra'].delete('missing') || true }

      expect(Monitorio.capture_message('lost')).to be_nil
      expect(captured_events).to be_empty
      expect(log.string).to include('WARN', 'before_send', 'TrueClass')
    end

    it 'gives the hook the exception in the hint, and an empty hint for a message' do
      hints = []
      Monitorio.before_send = lambda do |event, hint|
        hints << hint
        event
      end
      error = RuntimeError.new('with a hint')

      Monitorio.capture_exception(error)
      Monitorio.capture_message('without an exception')

      expect(hints.length).to eq(2)
      expect(hints.first[:exception]).to equal(error)
      expect(hints.last).to eq({})
    end

    it 'runs once for each event and gets the finished event' do
      seen = []
      Monitorio.before_send = lambda do |event, _hint|
        seen << event.keys
        event
      end
      Monitorio.set_tag(:region, 'eu')
      Monitorio.add_breadcrumb('step')

      Monitorio.capture_message('finished event')

      expect(seen.length).to eq(1)
      expect(seen.first).to include('event_id', 'timestamp', 'tags', 'breadcrumbs', 'message', 'sdk')
    end

    it 'runs once for the exception of a job that fails, and not for the pings' do
      allow_any_instance_of(Monitorio::Monitor).to receive(:ping).and_return(true)
      calls = 0
      Monitorio.before_send = lambda do |_event, _hint|
        calls += 1
        nil
      end

      expect(Monitorio.job('job-ok') { 42 }).to eq(42)
      expect(calls).to eq(0)

      raised = nil
      begin
        Monitorio.job('job-fails') { raise 'dropped by the hook' }
      rescue RuntimeError => e
        raised = e
      end
      Monitorio::Capture.capture_atexit_exception(raised)

      expect(calls).to eq(1)
      expect(captured_events).to be_empty
    end

    it 'accepts nil and anything that responds to call, and nothing else' do
      expect { Monitorio.before_send = :not_callable }.to raise_error(ArgumentError, /before_send/)
      expect(Monitorio.before_send).to be_nil

      hook = proc { |event| event }
      Monitorio.before_send = hook
      expect(Monitorio.before_send).to equal(hook)
      Monitorio.before_send = nil
      expect(Monitorio.before_send).to be_nil
    end
  end

  describe 'frame shaping' do
    it 'splits module/function, omits template functions, shapes in_app/filename, and drops duplicate outer traces' do
      root = '/srv/shop'
      Monitorio.project_root = root

      shared_bt = [
        "#{root}/app/views/orders/show.html.erb:7:in 'ActionView::Base#_app_views_orders_show_html_erb___775481263026545216_6016'",
        "#{root}/app/services/orders/service.rb:42:in 'Orders::Service#charge'",
        "#{root}/app/services/orders/service.rb:18:in 'block in Orders::Service#run'",
        '/usr/local/bundle/gems/rack-3.0.0/lib/rack/builder.rb:10:in `Kernel#public_send\''
      ]

      inner = RuntimeError.new('nil method')
      inner.set_backtrace(shared_bt)

      outer = nil
      begin
        begin
          raise inner
        rescue RuntimeError
          err = StandardError.new('template failed')
          err.set_backtrace(shared_bt.dup)
          raise err
        end
      rescue StandardError => e
        outer = e
      end

      Monitorio.capture_exception(outer)

      expect(captured_events.length).to eq(1)
      values = captured_events.first['exception']['values']
      expect(values.length).to eq(2)

      inner_value, outer_value = values
      expect(outer_value).not_to have_key('stacktrace')

      frames = inner_value['stacktrace']['frames']
      gem_frame, block_frame, service_frame, template_frame = frames

      expect(gem_frame['in_app']).to be(false)
      expect(gem_frame['module']).to eq('Kernel')
      expect(gem_frame['function']).to eq('public_send')

      expect(block_frame['in_app']).to be(true)
      expect(block_frame['filename']).to eq('app/services/orders/service.rb')
      expect(block_frame['abs_path']).to eq("#{root}/app/services/orders/service.rb")
      expect(block_frame).not_to have_key('module')
      expect(block_frame['function']).to eq('block in Orders::Service#run')

      expect(service_frame['in_app']).to be(true)
      expect(service_frame['filename']).to eq('app/services/orders/service.rb')
      expect(service_frame['module']).to eq('Orders::Service')
      expect(service_frame['function']).to eq('charge')

      expect(template_frame['in_app']).to be(true)
      expect(template_frame['filename']).to eq('app/views/orders/show.html.erb')
      expect(template_frame).not_to have_key('function')
    end
  end

  describe 'in-app frames' do
    def frames_for(backtrace)
      error = RuntimeError.new('frames')
      error.set_backtrace(backtrace)
      Monitorio.capture_exception(error)
      captured_events.last['exception']['values'].last['stacktrace']['frames'].reverse
    end

    it 'marks every frame under project_root as in-app, except vendor and gem paths' do
      root = '/srv/shop'
      Monitorio.project_root = root

      frames = frames_for(
        [
          "#{root}/scripts/nightly/export.rb:3:in 'Export#run'",
          "#{root}/export.rb:9:in '<main>'",
          "#{root}/app/models/order.rb:4:in 'Order#total'",
          "#{root}/vendor/bundle/ruby/3.3.0/gems/rack-3.0.0/lib/rack.rb:1:in 'Rack#call'",
          "#{root}/vendor/plugins/legacy/lib/legacy.rb:1:in 'Legacy#run'",
          "/opt/other/lib/tool.rb:5:in 'Tool#run'",
          "<internal:kernel>:187:in 'Kernel#loop'"
        ]
      )

      expect(frames.map { |f| f['in_app'] }).to eq([true, true, true, false, false, false, false])
      expect(frames.first(3).map { |f| f['filename'] }).to eq(
        ['scripts/nightly/export.rb', 'export.rb', 'app/models/order.rb']
      )
    end

    it 'does not mark files of the Ruby installation as in-app when they are under project_root' do
      Monitorio.project_root = '/'

      frames = frames_for(
        [
          "/srv/shop/run.rb:9:in '<main>'",
          "#{RbConfig::CONFIG['rubylibdir']}/json/common.rb:1:in 'JSON.parse'"
        ]
      )

      expect(frames.map { |f| f['in_app'] }).to eq([true, false])
    end
  end

  describe 'source context' do
    def capture_with_frames(path, *linenos)
      error = RuntimeError.new('source context')
      error.set_backtrace(linenos.map { |lineno| "#{path}:#{lineno}:in 'run'" })
      Monitorio.capture_exception(error)
      captured_events.last['exception']['values'].last['stacktrace']['frames'].reverse
    end

    it 'reads a source file once for many frames and many events' do
      Dir.mktmpdir('monitorio-source') do |dir|
        path = File.join(dir, 'job.rb')
        File.write(path, (1..30).map { |i| "line #{i}\n" }.join)
        allow(File).to receive(:readlines).and_call_original
        expect(File).to receive(:readlines).with(path).once.and_call_original

        first = capture_with_frames(path, 10, 20)
        second = capture_with_frames(path, 30)

        expect(first.map { |f| f['context_line'] }).to eq(['line 10', 'line 20'])
        expect(first.first['pre_context']).to eq(['line 5', 'line 6', 'line 7', 'line 8', 'line 9'])
        expect(second.first['context_line']).to eq('line 30')
        expect(second.first['post_context']).to eq([])
      end
    end

    it 'reads a source file again after the file changes' do
      Dir.mktmpdir('monitorio-source') do |dir|
        path = File.join(dir, 'job.rb')
        File.write(path, "old line 1\nold line 2\n")
        File.utime(Time.at(1_700_000_000), Time.at(1_700_000_000), path)
        expect(capture_with_frames(path, 2).first['context_line']).to eq('old line 2')

        File.write(path, "new line 1\nnew line 2\n")
        File.utime(Time.at(1_700_000_060), Time.at(1_700_000_060), path)
        expect(capture_with_frames(path, 2).first['context_line']).to eq('new line 2')
      end
    end

    it 'keeps a bounded number of files' do
      Dir.mktmpdir('monitorio-source') do |dir|
        paths = Array.new(Monitorio::Capture::SOURCE_CACHE_FILES + 5) do |i|
          File.join(dir, "file_#{i}.rb").tap { |path| File.write(path, "line of file #{i}\n") }
        end
        paths.each { |path| expect(capture_with_frames(path, 1).first['context_line']).to start_with('line of file') }

        cache = Monitorio::Capture.instance_variable_get(:@source_cache)
        expect(cache.size).to be <= Monitorio::Capture::SOURCE_CACHE_FILES
      end
    end
  end

  describe 'local variables' do
    def raise_with_locals
      order_id = 42
      user_password = 'super-secret-password'
      raw_number = '4111-1111-1111-1111'
      non_luhn_number = '4111-1111-1111-1112'
      raise StandardError, 'charge failed'
    end

    it 'captures locals by default and filters denylisted names and Luhn-valid card numbers' do
      begin
        raise_with_locals
      rescue StandardError => e
        Monitorio.capture_exception(e)
      end

      expect(captured_events.length).to eq(1)
      top_frame = captured_events.first['exception']['values'].last['stacktrace']['frames'].last
      vars = top_frame['vars']

      expect(vars['order_id']).to eq('42')
      expect(vars['user_password']).to eq('[Filtered]')
      expect(vars['raw_number']).to eq('[Filtered]')
      expect(vars['non_luhn_number']).to eq('"4111-1111-1111-1112"')
    end

    it 'is off by default' do
      lib = File.expand_path('../lib', __dir__)
      script = <<~RUBY
        require 'monitorio'
        Monitorio.logger = nil
        Monitorio.ingest_key = '#{'0' * 32}'
        sent = []
        transport = Object.new
        transport.define_singleton_method(:submit_event) { |event| sent << event; true }
        transport.define_singleton_method(:flush) { |timeout: 2.0| true }
        Monitorio::Ingest.set_transport(transport)
        begin
          order_note = 'value of a local variable'
          raise "failed for \#{order_note.length}"
        rescue StandardError => e
          Monitorio.capture_exception(e)
        end
        frames = sent.first['exception']['values'].last['stacktrace']['frames']
        print [Monitorio.include_local_variables, frames.any? { |frame| frame.key?('vars') },
               Monitorio::LocalVariables.enabled?].inspect
      RUBY
      out, status = Open3.capture2e({ 'MONITORIO_INGEST_KEY' => nil, 'CRONITOR_INGEST_KEY' => nil }, RbConfig.ruby, '-I', lib, '-e', script)

      expect(status).to be_success, out
      expect(out).to eq('[false, false, false]')
    end

    it 'omits locals when include_local_variables is false' do
      Monitorio.include_local_variables = false

      begin
        raise_with_locals
      rescue StandardError => e
        Monitorio.capture_exception(e)
      end

      expect(captured_events.length).to eq(1)
      top_frame = captured_events.first['exception']['values'].last['stacktrace']['frames'].last
      expect(top_frame).not_to have_key('vars')
    end

    it 'leaves the host exception intact when inspect raises SystemStackError' do
      bad_class = Class.new do
        def inspect
          raise SystemStackError, 'stack level too deep'
        end
      end

      rescued = nil
      begin
        bad = bad_class.new
        raise ArgumentError, 'host error'
      rescue ArgumentError => e
        rescued = e
      end

      expect(rescued).to be_a(ArgumentError)
      Monitorio.capture_exception(rescued)

      expect(captured_events.length).to eq(1)
      vars = captured_events.first['exception']['values'].last['stacktrace']['frames'].last['vars']
      expect(vars['bad']).to start_with('<unrepresentable')

      second = nil
      begin
        raise KeyError, 'follow-up'
      rescue KeyError => e
        second = e
      end
      expect(second).to be_a(KeyError)
    end

    it 'checks the name of a local variable against the sensitive names once, not on every raise' do
      allow(Monitorio::LocalVariables).to receive(:sensitive_name?).and_call_original
      expect(Monitorio::LocalVariables).to receive(:sensitive_name?).with('probe_api_token').once.and_call_original

      captured = Array.new(3) do
        probe_api_token = 'tok_live_abc'
        raise ArgumentError, "raise with #{probe_api_token.length} characters"
      rescue ArgumentError => e
        e
      end
      Monitorio.capture_exception(captured.last)

      vars = captured_events.first['exception']['values'].last['stacktrace']['frames'].last['vars']
      expect(vars['probe_api_token']).to eq('[Filtered]')
    end

    it 'keeps the content and the encoding of a string local' do
      begin
        latin = "caf\xE9".dup.force_encoding('ISO-8859-1')
        long = 'x' * 5000
        raise ArgumentError, "strings of #{latin.length} and #{long.length} characters"
      rescue ArgumentError => e
        Monitorio.capture_exception(e)
      end

      vars = captured_events.first['exception']['values'].last['stacktrace']['frames'].last['vars']
      expect(vars['latin']).to eq("caf\xE9".dup.force_encoding('ISO-8859-1').inspect)
      expect(vars['long']).to eq("\"#{'x' * 255}")
    end

    it 'sends only the class name of an application object and does not read its instance variables' do
      stub_const('AccountRecord', Class.new do
        def initialize
          @new_record = false
          @attributes = { 'id' => 1, 'email' => 'ada-model@example.com' }
        end
      end)
      stub_const('Point', Struct.new(:x, :y))

      begin
        account = AccountRecord.new
        accounts = [account, account]
        by_role = { 'owner' => account }
        point = Point.new(1, account)
        raise ArgumentError, 'with a model in a local'
      rescue ArgumentError => e
        Monitorio.capture_exception(e)
      end

      vars = captured_events.first['exception']['values'].last['stacktrace']['frames'].last['vars']
      expect(vars['account']).to eq('#<AccountRecord>')
      expect(vars['accounts']).to eq('[#<AccountRecord>, #<AccountRecord>]')
      expect(vars['by_role']).to match(/\A\{"owner" ?=> ?#<AccountRecord>\}\z/)
      expect(vars['point']).to eq('#<struct Point x=1, y=#<AccountRecord>>')
      expect(JSON.generate(vars)).not_to include('ada-model@example.com', '@attributes', '@new_record')
    end

    it 'keeps raised exceptions marshalable with undumpable locals and adds no Monitorio ivars' do
      rescued = nil
      begin
        callback = -> { :ok }
        lock = Mutex.new
        grouped = Hash.new { |h, k| h[k] = [] }
        grouped[:a] << 1
        raise ArgumentError, 'marshalable'
      rescue ArgumentError => e
        rescued = e
      end

      expect(rescued.instance_variables).to be_empty
      copy = Marshal.load(Marshal.dump(rescued))
      expect(copy).to be_an(ArgumentError)
      expect(copy.message).to eq('marshalable')

      Monitorio.capture_exception(rescued)
      expect(rescued.instance_variables).to be_empty
      expect(captured_events.length).to eq(1)
      vars = captured_events.first['exception']['values'].last['stacktrace']['frames'].last['vars']
      expect(vars).to include('callback', 'lock', 'grouped')
    end
  end

  describe 'breadcrumb bounds and trimming' do
    it 'bounds breadcrumbs and drops them to stay under MAX_EVENT_BYTES' do
      Monitorio.add_breadcrumb('x' * 20_000)
      Monitorio.capture_message('bounded single crumb')
      single_msg = captured_events.last['breadcrumbs']['values'].first['message']
      expect(single_msg.bytesize).to eq(8 * 1024)

      Monitorio::Scope.reset!
      Monitorio.max_breadcrumbs = 200
      150.times { |i| Monitorio.add_breadcrumb("crumb #{i}: #{'a' * 8000}") }
      Monitorio.capture_message('oversized crumbs')

      bytes = Monitorio::Ingest.event_bytes(captured_events.last)
      expect(bytes.bytesize).to be <= Monitorio::Ingest::MAX_EVENT_BYTES
      parsed = JSON.parse(bytes)
      expect(parsed).not_to have_key('breadcrumbs')
      expect(parsed.dig('extra', '_trimmed')).to include('breadcrumbs dropped')
    end
  end

  describe 'event size limit' do
    def large_event(overrides = {})
      {
        'event_id' => 'a' * 32,
        'message' => { 'formatted' => 'large event' },
        'extra' => {},
        'contexts' => { 'runtime' => { 'name' => 'ruby' } }
      }.merge(overrides)
    end

    def frames_with_vars(bytes)
      values = [{ 'type' => 'RuntimeError', 'value' => 'boom',
                  'stacktrace' => { 'frames' => [{ 'filename' => 'app/a.rb', 'vars' => { 'blob' => 'v' * bytes } }] } }]
      { 'values' => values }
    end

    def crumbs(count, bytes)
      { 'values' => Array.new(count) { |i| { 'message' => "crumb #{i} #{'c' * bytes}" } } }
    end

    it 'limits the event JSON to 200 KB' do
      expect(Monitorio::Ingest::MAX_EVENT_BYTES).to eq(200_000)
    end

    it 'sends an event of 200 KB or less without changes' do
      event = large_event('breadcrumbs' => crumbs(20, 8000))
      parsed = JSON.parse(Monitorio::Ingest.event_bytes(event))

      expect(parsed['breadcrumbs']['values'].length).to eq(20)
      expect(parsed['extra']).not_to have_key('_trimmed')
    end

    it 'trims an event over 200 KB and names what it dropped' do
      event = large_event('breadcrumbs' => crumbs(40, 8000))
      bytes = Monitorio::Ingest.event_bytes(event)

      expect(bytes.bytesize).to be <= 200_000
      parsed = JSON.parse(bytes)
      expect(parsed).not_to have_key('breadcrumbs')
      expect(parsed.dig('extra', '_trimmed')).to eq('breadcrumbs dropped: event over 200 KB')
    end

    it 'drops local variables first and keeps breadcrumbs when that is enough' do
      event = large_event('exception' => frames_with_vars(150_000), 'breadcrumbs' => crumbs(10, 8000))
      parsed = JSON.parse(Monitorio::Ingest.event_bytes(event))

      expect(parsed['exception']['values'].first['stacktrace']['frames'].first).not_to have_key('vars')
      expect(parsed['breadcrumbs']['values'].length).to eq(10)
      expect(parsed.dig('extra', '_trimmed')).to eq('local variables dropped: event over 200 KB')
    end

    it 'drops request data and contexts last' do
      event = large_event('request' => { 'data' => 'r' * 150_000 }, 'contexts' => { 'big' => { 'k' => 'c' * 150_000 } })
      bytes = Monitorio::Ingest.event_bytes(event)

      expect(bytes.bytesize).to be <= 200_000
      parsed = JSON.parse(bytes)
      expect(parsed).not_to have_key('request')
      expect(parsed['contexts']).to eq('big' => { 'k' => 'c' * 150_000 })
      expect(parsed.dig('extra', '_trimmed')).to eq('request dropped: event over 200 KB')

      both = large_event('request' => { 'url' => 'http://example.com/' },
                         'contexts' => { 'big' => { 'k' => 'c' * 250_000 } })
      parsed = JSON.parse(Monitorio::Ingest.event_bytes(both))
      expect(parsed).not_to have_key('request')
      expect(parsed).not_to have_key('contexts')
      expect(parsed.dig('extra', '_trimmed')).to eq('request dropped; contexts dropped: event over 200 KB')
    end

    it 'does not queue an event that is still over the limit after every trim' do
      log = StringIO.new
      Monitorio.logger = Logger.new(log)
      sent = []
      transport = Monitorio::Ingest::Transport.new(send: ->(*args) { sent << args })
      event = large_event('message' => { 'formatted' => 'm' * 250_000 })

      expect(Monitorio::Ingest.event_bytes(event)).to be_nil
      expect(transport.submit_event(event)).to be(false)
      transport.flush(timeout: 1.0)
      expect(sent).to be_empty
      expect(log.string).to include('over 200 KB after trimming')
    end
  end

  describe 'captured and opted-out marks' do
    it 'keeps the captured mark while the exception object is alive' do
      error = RuntimeError.new('marked as captured')
      Monitorio.capture_exception(error)
      GC.start

      expect(Monitorio::Capture.captured?(error)).to be(true)
      expect(Monitorio::Capture.captured?(RuntimeError.new('another object'))).to be(false)
    end

    it 'keeps the opt-out mark while the exception object is alive' do
      error = RuntimeError.new('marked as opted out')
      Monitorio::Capture.mark_opted_out(error)
      GC.start

      expect(Monitorio::Capture.opted_out?(error)).to be(true)
      expect(Monitorio::Capture.captured?(error)).to be(false)
    end
  end

  describe 'at_exit capture' do
    it 'skips an exception re-raised from Monitorio.job with capture_exceptions: false' do
      allow_any_instance_of(Monitorio::Monitor).to receive(:ping).and_return(true)

      raised = nil
      begin
        Monitorio.job('opt-out-job', capture_exceptions: false) do
          raise RuntimeError, 'opted out failure'
        end
      rescue RuntimeError => e
        raised = e
      end

      expect(raised).to be_a(RuntimeError)
      Monitorio::Capture.capture_atexit_exception(raised)
      expect(captured_events).to be_empty
    end
  end
end
