# frozen_string_literal: true

require 'openssl'
require 'socket'
require 'timeout'

module Monitorio
  # The hosts that pings and error events are sent to, and the order they are tried in.
  module Hosts
    US_HOSTS = %w[https://ingest.monitor.io https://cronitor.link https://monitor.io].freeze
    EU_HOSTS = %w[https://eu.ingest.monitor.io https://eu.cronitor.link].freeze
    REMEMBER_SECONDS = 300
    # Raised when a request got no HTTP response: DNS, connection, TLS and timeout failures.
    NO_RESPONSE_ERRORS = [
      SocketError, SystemCallError, Timeout::Error, OpenSSL::SSL::SSLError, EOFError, IOError
    ].freeze

    @lock = Mutex.new
    @answered = nil

    class << self
      # The base URLs to try, in order, for a base URL from Ingest.base_url. The first two hosts
      # of a list select it. Any other URL (a proxy, another scheme or port, https://monitor.io)
      # is tried alone.
      def list(base)
        [US_HOSTS, EU_HOSTS].find { |hosts| hosts.first(2).include?(base.downcase) } || [base]
      end

      # Yields each base URL of the list until the block returns, and returns what the block
      # returned. The block sends one request. One of NO_RESPONSE_ERRORS moves the walk to the
      # next host, and the error of the last host is raised when no host answers. Any other
      # error ends the walk and is raised.
      #
      # A fallback host that answers with a 2xx or 3xx status after an earlier host gave no
      # response is remembered for REMEMBER_SECONDS: later walks try it first and then the rest
      # of the list in order. If the remembered host fails to respond or answers with another
      # status, it is cleared and later walks start at the first host of the list again.
      def walk(base)
        all = list(base)
        start = remembered
        used_remembered = all.include?(start)
        hosts = used_remembered ? [start] + (all - [start]) : all
        hosts.each_with_index do |host, index|
          response = yield(host)
          if index.positive? && host != all.first && ok_response?(response)
            remember(host)
          elsif used_remembered && index.zero? && !ok_response?(response)
            forget(start)
          end
          return response
        rescue *NO_RESPONSE_ERRORS
          forget(start) if used_remembered && index.zero?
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

      def ok_response?(response)
        code = response.respond_to?(:code) ? response.code : nil
        code.is_a?(Integer) && code.between?(200, 399)
      end

      def remembered
        @lock.synchronize do
          host, at = @answered
          host if at && now - at < REMEMBER_SECONDS
        end
      end

      def remember(host)
        @lock.synchronize { @answered = host && [host, now] }
      end

      def forget(host)
        @lock.synchronize { @answered = nil if @answered&.first == host }
      end

      def now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
