# frozen_string_literal: true

require 'spec_helper'
require 'stringio'

RSpec.describe 'Cronitor core error capture' do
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
      ingest_key: Cronitor.ingest_key,
      ingest_url: Cronitor.ingest_url,
      release: Cronitor.release,
      environment: Cronitor.environment,
      capture_exceptions: Cronitor.capture_exceptions,
      project_root: Cronitor.project_root,
      max_breadcrumbs: Cronitor.max_breadcrumbs,
      breadcrumbs_logger: Cronitor.breadcrumbs_logger,
      include_local_variables: Cronitor.include_local_variables,
      logger: Cronitor.logger
    }
    previous_transport = Cronitor::Ingest.set_transport(stub_transport)
    Cronitor::Scope.reset!
    Cronitor.logger = Logger.new(StringIO.new)
    Cronitor.ingest_key = 'ing_test_core'
    Cronitor.include_local_variables = true
    Cronitor.breadcrumbs_logger = %i[logger http]
    Cronitor.max_breadcrumbs = 100
    Cronitor.project_root = File.expand_path('..', __dir__)

    example.run
  ensure
    Cronitor::Scope.reset!
    Cronitor::Ingest.set_transport(previous_transport)
    saved.each { |k, v| Cronitor.public_send("#{k}=", v) }
  end

  describe 'scope isolation' do
    it 'isolates set_user and set_tag inside with_scope and restores after the block' do
      Cronitor.set_tag(:global_tag, 'yes')

      Cronitor.with_scope do
        Cronitor.set_user(id: 'usr_42', email: 'jane@example.com')
        Cronitor.set_tag(:request_id, 'req_123')
        Cronitor.capture_message('inside scope')
      end

      Cronitor.capture_message('after scope')

      expect(captured_events.length).to eq(2)

      inside, after = captured_events
      expect(inside['user']).to eq('id' => 'usr_42', 'email' => 'jane@example.com')
      expect(inside['tags']).to include('global_tag' => 'yes', 'request_id' => 'req_123')

      expect(after).not_to have_key('user')
      expect(after['tags']).to include('global_tag' => 'yes')
      expect(after['tags']).not_to have_key('request_id')
    end

    it 'propagates the isolated scope to threads started inside with_scope on Ruby >= 3.2' do
      skip 'Fiber storage requires Ruby >= 3.2' unless Cronitor::Scope::USE_FIBER_STORAGE

      Cronitor.with_scope do
        Cronitor.set_user(id: 'usr_thread')
        Cronitor.set_tag(:job_id, 'job_99')

        Thread.new do
          Cronitor.capture_message('from worker thread')
        end.join
      end

      expect(captured_events.length).to eq(1)
      event = captured_events.first
      expect(event['user']).to eq('id' => 'usr_thread')
      expect(event['tags']).to include('job_id' => 'job_99')
    end
  end

  describe 'frame shaping' do
    it 'splits module/function, omits template functions, shapes in_app/filename, and drops duplicate outer traces' do
      root = '/srv/shop'
      Cronitor.project_root = root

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

      Cronitor.capture_exception(outer)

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
        Cronitor.capture_exception(e)
      end

      expect(captured_events.length).to eq(1)
      top_frame = captured_events.first['exception']['values'].last['stacktrace']['frames'].last
      vars = top_frame['vars']

      expect(vars['order_id']).to eq('42')
      expect(vars['user_password']).to eq('[Filtered]')
      expect(vars['raw_number']).to eq('[Filtered]')
      expect(vars['non_luhn_number']).to eq('"4111-1111-1111-1112"')
    end

    it 'omits locals when include_local_variables is false' do
      Cronitor.include_local_variables = false

      begin
        raise_with_locals
      rescue StandardError => e
        Cronitor.capture_exception(e)
      end

      expect(captured_events.length).to eq(1)
      top_frame = captured_events.first['exception']['values'].last['stacktrace']['frames'].last
      expect(top_frame).not_to have_key('vars')
    end
  end
end
