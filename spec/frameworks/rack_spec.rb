# frozen_string_literal: true

# Runs against whatever Rack (and Sinatra, when present) the active Gemfile resolves to.
require 'spec_helper'
require 'rack'
require 'rack/mock'
require 'monitorio/rack'
require_relative 'support/capture_helper'

begin
  require 'sinatra/base'
rescue LoadError
  nil
end

RSpec.describe 'Rack integration against real Rack' do
  include FrameworkCaptureHelper

  let(:app) do
    Rack::Builder.new do
      use Monitorio::Rack::CaptureExceptions
      run(lambda do |env|
        case env['PATH_INFO']
        when '/boom' then raise KeyError.new('order exploded')
        when '/missing' then [404, { 'content-type' => 'text/plain' }, ['nope']]
        when '/notice', '/quiet-notice'
          FrameworkCaptureHelper.report_notice(tagged: env['PATH_INFO'] == '/notice')
          [200, { 'content-type' => 'text/plain' }, ['noticed']]
        else [200, { 'content-type' => 'text/plain' }, ['ok']]
        end
      end)
    end.to_app
  end

  it "sends exactly one event for an unhandled error (rack #{Rack.release})" do
    expect { Rack::MockRequest.new(app).post('/boom?token=tokenvalue', input: 'a=1') }.to raise_error(KeyError)

    expect(events.length).to eq(1)
    expect(mechanisms).to eq(['rack'])
    expect(events.first['transaction']).to eq('/boom')
    expect(events.first['request']['method']).to eq('POST')
    expect(events.first['request']['query_string']).to eq('token=[Filtered]')
  end

  it 'sends nothing for 2xx and 4xx responses' do
    request = Rack::MockRequest.new(app)
    expect(request.get('/').status).to eq(200)
    expect(request.get('/missing').status).to eq(404)
    expect(events).to be_empty
  end

  it 'sends a message captured in a request with the data and the scope of that request' do
    response = Rack::MockRequest.new(app).post('/notice?token=tokenvalue', pii_headers.merge(input: 'a=1'))
    expect(response.status).to eq(200)

    expect(events.length).to eq(1)
    expect_notice(events.first)
    expect_notice_scope(events.first)
    expect(events.first['transaction']).to eq('/notice')
    expect(events.first['request']).to include('method' => 'POST', 'url' => 'http://example.org/notice',
                                               'query_string' => 'token=[Filtered]')
    expect_no_pii(events.first)
  end

  it 'keeps the tag and the breadcrumb of a request out of the message of the next request' do
    request = Rack::MockRequest.new(app)
    request.get('/notice')
    request.get('/quiet-notice')

    expect(events.map { |e| e['transaction'] }).to eq(['/notice', '/quiet-notice'])
    expect_notice_scope(events.first)
    expect_notice(events.last)
    expect_no_notice_scope(events.last)
  end

  if defined?(Sinatra::Base)
    it "uses the Sinatra route pattern as transaction (sinatra #{Sinatra::VERSION})" do
      sinatra_app = Class.new(Sinatra::Base) do
        use Monitorio::Rack::CaptureExceptions
        set :environment, :production
        set :host_authorization, { permitted_hosts: [] } if Sinatra::VERSION >= '4'
        get('/orders/:id/charge') { raise KeyError.new('charge failed') }
        get('/halt') { halt 422, 'unprocessable' }
      end

      request = Rack::MockRequest.new(sinatra_app)
      expect(request.get('/halt').status).to eq(422)
      expect(request.get('/orders/17/charge').status).to eq(500)

      expect(events.length).to eq(1)
      expect(events.first['transaction']).to eq('/orders/:id/charge')
    end

    it 'sends a message captured in a Sinatra route with the request data and the scope' do
      sinatra_app = Class.new(Sinatra::Base) do
        use Monitorio::Rack::CaptureExceptions
        set :environment, :production
        set :host_authorization, { permitted_hosts: [] } if Sinatra::VERSION >= '4'
        post('/orders/:id/notice') do
          FrameworkCaptureHelper.report_notice
          'noticed'
        end
      end

      response = Rack::MockRequest.new(sinatra_app).post('/orders/17/notice', pii_headers)
      expect(response.status).to eq(200)

      expect(events.length).to eq(1)
      expect_notice(events.first)
      expect_notice_scope(events.first)
      expect(events.first['request']).to include('method' => 'POST', 'url' => 'http://example.org/orders/17/notice')
      expect_no_pii(events.first)
    end

    it 'uses the Sinatra route pattern as transaction for a message and a handled error in a route' do
      sinatra_app = Class.new(Sinatra::Base) do
        use Monitorio::Rack::CaptureExceptions
        set :environment, :production
        set :host_authorization, { permitted_hosts: [] } if Sinatra::VERSION >= '4'
        before { Monitorio.capture_message('before filter') }

        get('/orders/:id/notice') do
          Monitorio.capture_message('stock is low')
          begin
            raise KeyError.new('no stock')
          rescue KeyError => e
            Monitorio.capture_exception(e)
          end
          Monitorio.with_scope { Monitorio.capture_message('in a nested scope') }
          'noticed'
        end
        get('/orders/:id/named') do
          Monitorio::Scope.current.transaction = 'orders#named'
          Monitorio.capture_message('named by the application')
          'named'
        end
      end

      request = Rack::MockRequest.new(sinatra_app)
      expect(request.get('/orders/17/notice').status).to eq(200)
      expect(request.get('/orders/18/named').status).to eq(200)

      names = events.map { |event| [event.dig('message', 'formatted') || 'error', event['transaction']] }
      expect(names).to eq(
        [['before filter', '/orders/17/notice'], ['stock is low', '/orders/:id/notice'],
         ['error', '/orders/:id/notice'], ['in a nested scope', '/orders/:id/notice'],
         ['before filter', '/orders/18/named'], ['named by the application', 'orders#named']]
      )
    end
  end
end
