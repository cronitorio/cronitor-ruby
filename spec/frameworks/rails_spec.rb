# frozen_string_literal: true

# Boots a minimal real Rails application. Skipped entirely when Rails is not in the bundle
# (the default Gemfile); run through gemfiles/rails_*.gemfile in CI.
begin
  require 'logger'
  require 'rails'
  require 'action_controller/railtie'
  require 'action_view/railtie'
  require 'active_job/railtie'
rescue LoadError
  return
end

require 'spec_helper'
require 'rack/mock'
require 'monitorio/rails'
require_relative 'support/capture_helper'

Monitorio.ingest_key = FrameworkCaptureHelper::INGEST_KEY

class MonitorioSpecRailsApp < Rails::Application
  config.root = File.expand_path('support', __dir__)
  config.load_defaults "#{Rails::VERSION::MAJOR}.#{Rails::VERSION::MINOR}".to_f
  config.eager_load = false
  config.secret_key_base = 'a' * 64
  config.hosts.clear
  config.consider_all_requests_local = false
  config.logger = Logger.new(IO::NULL)
  config.active_job.queue_adapter = :inline
  config.action_controller.allow_forgery_protection = false
end
Rails.application.initialize!

class MonitorioSpecJob < ActiveJob::Base
  def perform(_email)
    raise IOError.new('job failed')
  end
end

class MonitorioSpecMonitoredJob < ActiveJob::Base
  include Monitorio::ActiveJob

  def perform(_email)
    raise IOError.new('monitored job failed')
  end
end

class MonitorioSpecNoticeJob < ActiveJob::Base
  def perform(_email, tagged: true)
    FrameworkCaptureHelper.report_notice(tagged: tagged)
  end
end

class MonitorioSpecController < ActionController::Base
  def ok
    render plain: 'ok'
  end

  def report
    FrameworkCaptureHelper.report_notice
    render plain: 'noticed'
  end

  def quiet_report
    FrameworkCaptureHelper.report_notice(tagged: false)
    render plain: 'noticed'
  end

  def client
    render plain: request.remote_ip
  end

  def explode
    raise KeyError.new('order exploded')
  end

  def handled
    Rails.error.handle(ArgumentError) { raise ArgumentError.new('handled') }
    render plain: 'handled'
  end

  def broken_view
    render inline: '<%= raise KeyError.new("missing price") %>'
  end

  def job
    MonitorioSpecJob.perform_later('ada@example.com')
    render plain: 'unreachable'
  end

  def monitored_job
    MonitorioSpecMonitoredJob.perform_later('ada@example.com')
    render plain: 'unreachable'
  end
end

Rails.application.routes.draw do
  get '/ok', to: 'monitorio_spec#ok'
  get '/client', to: 'monitorio_spec#client'
  get '/explode', to: 'monitorio_spec#explode'
  get '/handled', to: 'monitorio_spec#handled'
  get '/broken_view', to: 'monitorio_spec#broken_view'
  get '/job', to: 'monitorio_spec#job'
  get '/monitored_job', to: 'monitorio_spec#monitored_job'
  post '/signup', to: 'monitorio_spec#explode'
  post '/report', to: 'monitorio_spec#report'
  post '/quiet_report', to: 'monitorio_spec#quiet_report'
end

MONITORIO_SPEC_SIGNUP_BODY = JSON.generate(email: 'ada@example.com', plan: 'pro')

RSpec.describe "Rails integration against real Rails #{Rails.version}" do
  include FrameworkCaptureHelper

  let(:request) { Rack::MockRequest.new(Rails.application) }

  it 'installs the middleware, the ActiveJob hook and the controller concern' do
    names = Rails.application.middleware.map { |m| m.klass.to_s }
    expect(names).to include('Monitorio::Rails::CaptureExceptions', 'Monitorio::Rails::RescuedExceptionInterceptor')
    expect(ActiveJob::Base.ancestors).to include(Monitorio::ActiveJob::Instrumentation)
  end

  it 'sends exactly one event for an unhandled controller error' do
    expect(request.get('/explode').status).to eq(500)

    expect(events.length).to eq(1)
    expect(mechanisms).to eq(['rails'])
    expect(events.first['transaction']).to eq('MonitorioSpecController#explode')
    expect(events.first['exception']['values'].last['mechanism']['handled']).to be(false)
  end

  it 'sends nothing for successful requests and routing errors' do
    expect(request.get('/ok').status).to eq(200)
    expect(request.get('/no-such-route').status).to eq(404)
    expect(events).to be_empty
  end

  it 'sends no event for the IP spoofing error of Rails, whose message holds the client addresses' do
    expect(request.get('/client', 'REMOTE_ADDR' => '203.0.113.9').body).to eq('203.0.113.9')
    response = request.get('/client', 'HTTP_CLIENT_IP' => '203.0.113.77', 'HTTP_X_FORWARDED_FOR' => '192.0.2.99')

    expect(response.status).to eq(500)
    expect(events).to be_empty
  end

  it 'sends a message captured in a controller action with the data of that request' do
    expect(request.post('/report', pii_headers).status).to eq(200)

    expect(events.map { |e| e['transaction'] }).to eq(['MonitorioSpecController#report'])
    expect_notice(events.first)
    expect(events.first['request']).to include('method' => 'POST', 'url' => 'http://example.org/report')
    expect_no_pii(events.first)
  end

  it 'keeps the tag and the breadcrumb of a request out of the message of the next request' do
    request.post('/report')
    request.post('/quiet_report')

    expect_notice_scope(events.first)
    expect_notice(events.last)
    expect_no_notice_scope(events.last)
  end

  it 'sends one handled event for Rails.error.handle' do
    expect(request.get('/handled').status).to eq(200)

    expect(events.length).to eq(1)
    expect(events.first['exception']['values'].last['mechanism']['handled']).to be(true)
  end

  it 'sends exactly one event for a failing ActiveJob run inline in a request' do
    expect(request.get('/job').status).to eq(500)

    expect(events.length).to eq(1)
    expect(mechanisms).to eq(['active_job'])
    expect(events.first['transaction']).to eq('MonitorioSpecJob')
  end

  it 'sends the types of the job arguments and not the values by default' do
    request.get('/job')

    expect(events.first['contexts']['active_job']).to include('argument_types' => ['String'])
    expect(JSON.generate(events.first['contexts'])).not_to include('ada@example.com')
  end

  it 'describes the running job in the event of a job that includes Monitorio::ActiveJob' do
    Monitorio.api_key = 'fake_api_key_spec'
    allow(Monitorio).to receive(:safe_ping).and_return(true)
    expect(request.get('/monitored_job').status).to eq(500)

    expect(events.length).to eq(1)
    expect(events.first['contexts']['active_job']).to include('executions' => 1, 'argument_types' => ['String'])
  end

  it 'sends a message captured in a job that succeeds with the data of that job' do
    job = MonitorioSpecNoticeJob.perform_later('ada@example.com')

    expect(events.map { |e| e['transaction'] }).to eq(['MonitorioSpecNoticeJob'])
    expect_notice(events.first)
    expect(events.first['contexts']['active_job']).to include('job_id' => job.job_id, 'argument_types' => ['String'])
    expect(JSON.generate(events.first)).not_to include('ada@example.com')
  end

  it 'gives the message of a job the tags and the breadcrumb of that job only' do
    first = MonitorioSpecNoticeJob.perform_later('ada@example.com')
    second = MonitorioSpecNoticeJob.perform_later('ada@example.com', tagged: false)

    expect(events.map { |e| e['tags']['job_id'] }).to eq([first.job_id, second.job_id])
    expect_notice_scope(events.first)
    expect_no_notice_scope(events.last)
  end

  it 'sends no value of the request body by default' do
    response = request.post('/signup', 'CONTENT_TYPE' => 'application/json', input: MONITORIO_SPEC_SIGNUP_BODY)
    expect(response.status).to eq(500)

    expect(events.length).to eq(1)
    expect(events.first['request']).not_to have_key('data')
    expect(JSON.generate(events.first)).not_to include('ada@example.com')
  end

  it 'sends exactly one event for an error raised while rendering a view' do
    expect(request.get('/broken_view').status).to eq(500)

    expect(events.length).to eq(1)
    expect(events.first['exception']['values'].map { |v| v['type'] }).to eq(['KeyError'])
    expect(events.first['exception']['values'].last['mechanism']).to eq('type' => 'rails', 'handled' => false)
  end
end
