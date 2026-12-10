# frozen_string_literal: true

require 'logger'
require 'stringio'

# Shared setup for the real-framework specs in spec/frameworks. Events are collected by a stub transport,
# nothing leaves the process.
module FrameworkCaptureHelper
  INGEST_KEY = '0123456789abcdef0123456789abcdef'

  class StubTransport
    attr_reader :events

    def initialize
      @events = []
    end

    def submit_event(event)
      @events << event
      true
    end

    def flush(timeout: 2.0) # rubocop:disable Lint/UnusedMethodArgument
      true
    end
  end

  def self.included(base)
    base.let(:transport) { StubTransport.new }
    base.around do |example|
      saved = { api_key: Cronitor.api_key, ingest_key: Cronitor.ingest_key, logger: Cronitor.logger }
      previous = Cronitor::Ingest.set_transport(transport)
      Cronitor::Scope.reset!
      Cronitor.logger = Logger.new(StringIO.new)
      Cronitor.api_key = nil
      Cronitor.ingest_key = INGEST_KEY
      begin
        example.run
      ensure
        Cronitor::Scope.reset!
        Cronitor::Ingest.set_transport(previous)
        saved.each { |k, v| Cronitor.public_send("#{k}=", v) }
      end
    end
  end

  def events
    transport.events
  end

  def mechanisms
    events.map { |e| e['exception']['values'].last['mechanism']['type'] }
  end

  def exception_types
    events.map { |e| e['exception']['values'].last['type'] }
  end
end
