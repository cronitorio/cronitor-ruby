# frozen_string_literal: true

# End-to-end check against a real Sidekiq server process and Redis: start `sidekiq`, enqueue jobs and
# count the envelopes a local sink receives. Needs REDIS_URL; skipped when Sidekiq is not in the bundle.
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
  let(:log_path) { File.join(Dir.mktmpdir('cronitor-sidekiq-spec'), 'sidekiq.log') }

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

  def event_from(body)
    envelope = Zlib::GzipReader.new(StringIO.new(body)).read
    JSON.parse(envelope.lines[2])
  end

  it 'registers the server middleware by itself and sends exactly one event per failed job' do
    skip 'REDIS_URL is not set' unless ENV['REDIS_URL']

    thread = serve(sink, received)
    env = {
      'CRONITOR_INGEST_KEY' => '0123456789abcdef0123456789abcdef',
      'CRONITOR_INGEST_URL' => "http://127.0.0.1:#{sink.addr[1]}",
      'CRONITOR_API_KEY' => nil,
      'RUBYOPT' => "-I#{File.expand_path('../../lib', __dir__)}"
    }
    worker = File.expand_path('support/sidekiq_worker.rb', __dir__)
    pid = Process.spawn(env, 'bundle', 'exec', 'sidekiq', '-r', worker, '-q', 'cronitor_spec', '-c', '1',
                        '-e', 'production', out: log_path, err: log_path)
    begin
      booted = wait_for(60) { File.exist?(log_path) && File.read(log_path).include?('CRONITOR_SPEC middleware=') }
      expect(booted).to be(true), "sidekiq did not boot:\n#{File.exist?(log_path) ? File.read(log_path) : ''}"
      expect(File.read(log_path)).to match(/CRONITOR_SPEC middleware=.*Cronitor::Sidekiq::ServerMiddleware/)

      Sidekiq::Client.push('class' => 'CronitorSpecOkWorker', 'args' => [], 'queue' => 'cronitor_spec',
                           'retry' => false)
      Sidekiq::Client.push('class' => 'CronitorSpecFailingWorker', 'args' => ['ada@example.com'],
                           'queue' => 'cronitor_spec', 'retry' => false)

      wait_for(30) { !received.empty? }
      sleep 2 # a duplicate would arrive right after the first event
    ensure
      Process.kill('TERM', pid)
      Process.wait(pid)
      sink.close
      thread.kill
    end

    requests = Array.new(received.size) { received.pop }
    expect(requests.length).to eq(1), File.read(log_path)
    request_line, body = requests.first
    expect(request_line).to start_with('POST /e')
    event = event_from(body)
    expect(event['exception']['values'].last['mechanism']['type']).to eq('sidekiq')
    expect(event['transaction']).to eq('Sidekiq/CronitorSpecFailingWorker')
  end
end
