# frozen_string_literal: true

# End-to-end check against a real Sidekiq server process and Redis: start `sidekiq`, enqueue jobs and
# look at the requests that a local sink receives. Needs REDIS_URL; skipped when Sidekiq is not in the bundle.
begin
  require 'sidekiq'
rescue LoadError
  return
end

require 'spec_helper'
require 'json'
require 'socket'
require 'stringio'
require 'tmpdir'
require 'zlib'

RSpec.describe "Sidekiq integration against real Sidekiq #{Sidekiq::VERSION}" do
  let(:received) { Queue.new }
  let(:sink) { TCPServer.new('127.0.0.1', 0) }
  let(:log_path) { File.join(Dir.mktmpdir('monitorio-sidekiq-spec'), 'sidekiq.log') }

  before { skip 'REDIS_URL is not set' unless ENV['REDIS_URL'] }

  def serve(server, queue)
    Thread.new do
      loop do
        client = server.accept
        request_line = client.gets.to_s
        length = 0
        while (line = client.gets) && line != "\r\n"
          length = line.split(':', 2).last.to_i if line.downcase.start_with?('content-length:')
        end
        body = length.positive? ? client.read(length) : ''
        client.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}")
        client.close
        queue << [request_line, body]
      end
    rescue IOError, SystemCallError
      nil
    end
  end

  def wait_for(timeout)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    sleep 0.2 until yield || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    yield
  end

  def log
    File.exist?(log_path) ? File.read(log_path) : ''
  end

  def event_from(body)
    envelope = Zlib::GzipReader.new(StringIO.new(body)).read
    JSON.parse(envelope.lines[2])
  end

  # Starts a Sidekiq server with the given Monitorio settings, runs the jobs (by default one job that
  # succeeds and one job that fails), and returns the requests that the sink received.
  def run_jobs(settings, jobs = [['MonitorioSpecOkWorker', []], ['MonitorioSpecFailingWorker', ['ada@example.com']]])
    thread = serve(sink, received)
    env = {
      'MONITORIO_INGEST_KEY' => nil,
      'CRONITOR_INGEST_KEY' => nil,
      'MONITORIO_API_KEY' => nil,
      'CRONITOR_API_KEY' => nil,
      'MONITORIO_INGEST_URL' => "http://127.0.0.1:#{sink.addr[1]}",
      'RUBYOPT' => "-I#{File.expand_path('../../lib', __dir__)}"
    }.merge(settings)
    worker = File.expand_path('support/sidekiq_worker.rb', __dir__)
    pid = Process.spawn(env, 'bundle', 'exec', 'sidekiq', '-r', worker, '-q', 'monitorio_spec', '-c', '1',
                        '-e', 'production', out: log_path, err: log_path)
    begin
      booted = wait_for(60) { log.include?('MONITORIO_SPEC middleware=') }
      expect(booted).to be(true), "sidekiq did not boot:\n#{log}"

      jobs.each do |worker_class, args, options|
        Sidekiq::Client.push({ 'class' => worker_class, 'args' => args, 'queue' => 'monitorio_spec', 'retry' => false }
          .merge(options || {}))
      end

      done = wait_for(30) { log.scan('MONITORIO_SPEC performed').length == jobs.length }
      expect(done).to be(true), "the jobs did not run:\n#{log}"
      sleep 2 # a ping, an event or a duplicate would arrive right after the job
    ensure
      Process.kill('TERM', pid)
      Process.wait(pid)
      sink.close
      thread.kill
    end
    Array.new(received.size) { received.pop }
  end

  it 'registers the middleware by itself, and with only an ingest key pings and sends one event per failed job' do
    requests = run_jobs('MONITORIO_INGEST_KEY' => '0123456789abcdef0123456789abcdef')

    expect(log).to match(/MONITORIO_SPEC middleware=.*Monitorio::Sidekiq::ServerMiddleware/)
    expect(ping_names(requests, '0123456789abcdef0123456789abcdef').compact).to match_array(all_pings), log
    posts = requests.select { |line, _body| line.start_with?('POST /e') }
    expect(posts.length).to eq(1), log
    _request_line, body = posts.first
    event = event_from(body)
    expect(event['exception']['values'].last['mechanism']['type']).to eq('sidekiq')
    expect(event['transaction']).to eq('Sidekiq/MonitorioSpecFailingWorker')
    expect(event['contexts']['sidekiq']).to include('arg_types' => ['String'])
    expect(JSON.generate(event['contexts'])).not_to include('ada@example.com')
  end

  it 'sends a message captured in a job that succeeds with the data and the scope of that job only' do
    requests = run_jobs({ 'MONITORIO_INGEST_KEY' => '0123456789abcdef0123456789abcdef' },
                        [['MonitorioSpecNoticeWorker', ['ada@example.com', true]],
                         ['MonitorioSpecNoticeWorker', ['ada@example.com', false]]])

    events = requests.select { |line, _body| line.start_with?('POST /e') }.map { |_line, body| event_from(body) }
    expect(events.map { |e| e['message']['formatted'] }).to contain_exactly('stock is low', 'stock is back'), log
    quiet, tagged = events.sort_by { |e| e['message']['formatted'] }

    expect(tagged['level']).to eq('warning')
    expect(tagged).not_to have_key('exception')
    expect(JSON.generate(tagged)).not_to include('mechanism', 'ada@example.com')
    expect(tagged['transaction']).to eq('Sidekiq/MonitorioSpecNoticeWorker')
    expect(tagged['contexts']['sidekiq']).to include('class' => 'MonitorioSpecNoticeWorker', 'queue' => 'monitorio_spec',
                                                     'arg_types' => %w[String TrueClass])
    expect(tagged['tags']).to include('plan' => 'pro', 'queue' => 'monitorio_spec',
                                      'jid' => tagged['contexts']['sidekiq']['jid'])
    expect(tagged['breadcrumbs']['values'].map { |crumb| crumb['message'] }).to include('cart loaded')

    expect(quiet['tags']['jid']).not_to eq(tagged['tags']['jid'])
    expect(quiet['tags']).not_to have_key('plan')
    expect(JSON.generate(quiet)).not_to include('cart loaded', 'ada@example.com')
  end

  def ping_names(requests, key = 'fake_api_key_spec')
    requests.map(&:first).map { |line| line[%r{/p/#{key}/(\w+\?state=\w+)}, 1] }
  end

  def all_pings
    ['MonitorioSpecOkWorker?state=run', 'MonitorioSpecOkWorker?state=complete',
     'MonitorioSpecFailingWorker?state=run', 'MonitorioSpecFailingWorker?state=fail']
  end

  it 'sends pings for every worker class and no event with only an API key' do
    requests = run_jobs('MONITORIO_API_KEY' => 'fake_api_key_spec')

    expect(log).to match(/MONITORIO_SPEC middleware=.*Monitorio::Sidekiq::ServerMiddleware/)
    expect(requests.map(&:first).grep(/\APOST/)).to be_empty
    expect(ping_names(requests)).to match_array(all_pings), log
  end

  it 'sends nothing with only an API key and MONITORIO_AUTO_DISCOVER_SIDEKIQ=false' do
    requests = run_jobs('MONITORIO_API_KEY' => 'fake_api_key_spec', 'MONITORIO_AUTO_DISCOVER_SIDEKIQ' => 'false')

    expect(log).to match(/MONITORIO_SPEC middleware=.*Monitorio::Sidekiq::ServerMiddleware/)
    expect(requests).to be_empty, "#{requests.map(&:first).inspect}\n#{log}"
  end

  # `perform_async` copies the sidekiq_options of the worker class to the job. This spec pushes the
  # job by the name of the class, so it gives the option itself.
  it 'sends no ping for a job of a worker class with monitorio_disabled' do
    requests = run_jobs({ 'MONITORIO_API_KEY' => 'fake_api_key_spec' },
                        [['MonitorioSpecOkWorker', []], ['MonitorioSpecOkWorker', [], { 'monitorio_disabled' => true }]])

    expect(ping_names(requests)).to eq(['MonitorioSpecOkWorker?state=run', 'MonitorioSpecOkWorker?state=complete']), log
  end

  it 'sends each ping one time when the middleware of sidekiq-cronitor is also in the chain' do
    requests = run_jobs('MONITORIO_API_KEY' => 'fake_api_key_spec', 'MONITORIO_SPEC_LEGACY_MIDDLEWARE' => '1')

    chain = log[/MONITORIO_SPEC middleware=(\S+)/, 1].to_s.split(',')
    expect(chain).to include('Monitorio::Sidekiq::ServerMiddleware', 'Sidekiq::Cronitor::ServerMiddleware'), log
    expect(ping_names(requests)).to match_array(all_pings), log
  end

  it 'sends pings with only an API key when the application adds the middleware itself' do
    requests = run_jobs('MONITORIO_API_KEY' => 'fake_api_key_spec', 'MONITORIO_SPEC_ADD_MIDDLEWARE' => '1')

    expect(ping_names(requests)).to match_array(all_pings), log
  end

  it 'sends pings and one event with an API key and an ingest key' do
    requests = run_jobs('MONITORIO_API_KEY' => 'fake_api_key_spec',
                        'MONITORIO_INGEST_KEY' => '0123456789abcdef0123456789abcdef')

    lines = requests.map(&:first)
    expect(lines.grep(%r{\AGET /p/fake_api_key_spec/}).length).to eq(4), lines.inspect
    expect(lines.grep(%r{\APOST /e}).length).to eq(1), lines.inspect
  end
end
