# frozen_string_literal: true

require 'json'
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
      saved = { api_key: Monitorio.api_key, ingest_key: Monitorio.ingest_key, logger: Monitorio.logger }
      previous = Monitorio::Ingest.set_transport(transport)
      Monitorio::Scope.reset!
      Monitorio.logger = Logger.new(StringIO.new)
      Monitorio.api_key = nil
      Monitorio.ingest_key = INGEST_KEY
      begin
        example.run
      ensure
        Monitorio::Scope.reset!
        Monitorio::Ingest.set_transport(previous)
        saved.each { |k, v| Monitorio.public_send("#{k}=", v) }
      end
    end
  end

  # What application code does inside a request or a job: it writes a tag and a breadcrumb to the scope
  # and reports a message. With `tagged: false` it reports only the message.
  def self.report_notice(tagged: true)
    if tagged
      Monitorio.set_tag('plan', 'pro')
      Monitorio.add_breadcrumb('cart loaded', category: 'shop')
    end
    Monitorio.capture_message('stock is low', level: 'warning')
  end

  def events
    transport.events
  end

  # The event of report_notice: a message with its level, and no exception (so no mechanism).
  def expect_notice(event)
    expect(event['message']).to eq('formatted' => 'stock is low')
    expect(event['level']).to eq('warning')
    expect(event).not_to have_key('exception')
    expect(JSON.generate(event)).not_to include('mechanism')
  end

  # The tag and the breadcrumb that report_notice writes to the scope.
  def expect_notice_scope(event)
    expect(event['tags']).to include('plan' => 'pro')
    expect(breadcrumb_messages(event)).to include('cart loaded')
  end

  def expect_no_notice_scope(event)
    expect(event['tags']).not_to have_key('plan')
    expect(breadcrumb_messages(event)).not_to include('cart loaded')
  end

  # A cookie and client addresses. Without send_default_pii none of the values is in an event.
  def pii_headers
    { 'HTTP_COOKIE' => 'basket=cookievalue', 'HTTP_X_FORWARDED_FOR' => '203.0.113.7', 'REMOTE_ADDR' => '203.0.113.9' }
  end

  def expect_no_pii(event)
    expect(JSON.generate(event)).not_to include('cookievalue', '203.0.113.')
    expect(event).not_to have_key('user')
  end

  def breadcrumb_messages(event)
    event.fetch('breadcrumbs', {}).fetch('values', []).map { |crumb| crumb['message'] }
  end

  def mechanisms
    events.map { |e| e['exception']['values'].last['mechanism']['type'] }
  end

  def exception_types
    events.map { |e| e['exception']['values'].last['type'] }
  end
end
