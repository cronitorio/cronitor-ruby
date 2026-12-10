# frozen_string_literal: true

require 'openssl'
require 'socket'
require 'timeout'

module Cronitor
  # The hosts that pings and error events are sent to, and the order they are tried in.
  module Hosts
    US_EVENT_HOSTS = %w[https://ingest.monitor.io https://cronitor.link].freeze
    # cronitor.io takes pings and has no /e route for error events.
    US_PING_HOSTS = (US_EVENT_HOSTS + %w[https://cronitor.io]).freeze
    EU_HOSTS = %w[https://eu.ingest.monitor.io https://eu.cronitor.link].freeze
    REMEMBER_SECONDS = 300
    # Raised when a request got no HTTP response: DNS, connection, TLS and timeout failures.
    NO_RESPONSE_ERRORS = [
      SocketError, SystemCallError, Timeout::Error, OpenSSL::SSL::SSLError, EOFError, IOError
    ].freeze

    @lock = Mutex.new
    @answered = nil

    class << self
      # The base URLs to try, in order, for a base URL from Ingest.base_url. A URL that is not a
      # Cronitor ingest host (a proxy, another scheme or port) is tried alone.
      def list(base, events: false)
        case base.downcase
        when *US_EVENT_HOSTS then events ? US_EVENT_HOSTS : US_PING_HOSTS
        when *EU_HOSTS then EU_HOSTS
        else [base]
        end
      end

      # Yields each base URL of the list until the block returns, and returns what the block
      # returned. The block sends one request. One of NO_RESPONSE_ERRORS moves the walk to the
      # next host, and the error of the last host is raised when no host answers. Any other
      # error ends the walk and is raised.
      #
      # A host that answers after another one failed is remembered for REMEMBER_SECONDS: a walk
      # tries it first and then the rest of the list in order. An answer from the first host of
      # the list after the remembered host failed ends that early.
      def walk(base, events: false)
        all = list(base, events: events)
        start = remembered
        hosts = all.include?(start) ? [start] + (all - [start]) : all
        hosts.each_with_index do |host, index|
          response = yield(host)
          remember(host == all.first ? nil : host) if index.positive?
          return response
        rescue *NO_RESPONSE_ERRORS
          raise if host == hosts.last
        end
      end

      # True when a base URL has other hosts to fall back to. Each of them gets a request once.
      def several?(base)
        list(base).length > 1
      end

      # True when the error is from a walk through several hosts in which no host answered.
      def exhausted?(base, error)
        several?(base) && NO_RESPONSE_ERRORS.any? { |type| error.is_a?(type) }
      end

      private

      def remembered
        @lock.synchronize do
          host, at = @answered
          host if at && now - at < REMEMBER_SECONDS
        end
      end

      def remember(host)
        @lock.synchronize { @answered = host && [host, now] }
      end

      def now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
