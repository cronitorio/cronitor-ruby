# frozen_string_literal: true

# Runs against whatever Rack (and Sinatra, when present) the active Gemfile resolves to.
require 'spec_helper'
require 'rack'
require 'rack/mock'
require 'cronitor/rack'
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
      use Cronitor::Rack::CaptureExceptions
      run(lambda do |env|
        case env['PATH_INFO']
        when '/boom' then raise KeyError.new('order exploded')
        when '/missing' then [404, { 'content-type' => 'text/plain' }, ['nope']]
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

  if defined?(Sinatra::Base)
    it "uses the Sinatra route pattern as transaction (sinatra #{Sinatra::VERSION})" do
      sinatra_app = Class.new(Sinatra::Base) do
        use Cronitor::Rack::CaptureExceptions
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
  end
end
