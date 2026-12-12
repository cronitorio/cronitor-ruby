# frozen_string_literal: true

# Loaded by the Sidekiq CLI (`sidekiq -r`) in spec/frameworks/sidekiq_spec.rb. Requiring monitorio after
# Sidekiq is all an application does; the middleware must register itself.
require 'monitorio'

# Stands in for the middleware of the sidekiq-cronitor gem: the same class name, and the same pings.
if ENV['MONITORIO_SPEC_LEGACY_MIDDLEWARE'] == '1'
  module Sidekiq
    module Cronitor
      class ServerMiddleware
        def call(_worker, job_payload, _queue)
          monitor = ::Monitorio::Monitor.new(job_payload['class'])
          monitor.ping(state: 'run')
          result = yield
          monitor.ping(state: 'complete')
          result
        rescue StandardError => e
          monitor.ping(state: 'fail', message: e.to_s)
          raise
        end
      end
    end
  end
end

Sidekiq.configure_server do |config|
  if ENV['MONITORIO_SPEC_LEGACY_MIDDLEWARE'] == '1'
    config.server_middleware { |chain| chain.add Sidekiq::Cronitor::ServerMiddleware }
  end
  if ENV['MONITORIO_SPEC_ADD_MIDDLEWARE'] == '1'
    config.server_middleware { |chain| chain.add Monitorio::Sidekiq::ServerMiddleware }
  end

  config.on(:startup) do
    chain = config.respond_to?(:server_middleware) ? config.server_middleware : Sidekiq.server_middleware
    $stdout.puts "MONITORIO_SPEC middleware=#{chain.map { |entry| entry.klass.name }.join(',')}"
    $stdout.flush
  end
end

class MonitorioSpecFailingWorker
  include Sidekiq::Worker
  sidekiq_options retry: false, queue: 'monitorio_spec'

  def perform(_email)
    raise IOError.new('charge failed in sidekiq')
  ensure
    $stdout.puts 'MONITORIO_SPEC performed MonitorioSpecFailingWorker'
    $stdout.flush
  end
end

class MonitorioSpecOkWorker
  include Sidekiq::Worker
  sidekiq_options retry: false, queue: 'monitorio_spec'

  def perform
    $stdout.puts 'MONITORIO_SPEC performed MonitorioSpecOkWorker'
    $stdout.flush
  end
end

# Captures a message and succeeds. With `tagged` it first writes a tag and a breadcrumb to the scope.
class MonitorioSpecNoticeWorker
  include Sidekiq::Worker
  sidekiq_options retry: false, queue: 'monitorio_spec'

  def perform(_email, tagged)
    if tagged
      Monitorio.set_tag('plan', 'pro')
      Monitorio.add_breadcrumb('cart loaded', category: 'shop')
    end
    Monitorio.capture_message(tagged ? 'stock is low' : 'stock is back', level: 'warning')
    $stdout.puts 'MONITORIO_SPEC performed MonitorioSpecNoticeWorker'
    $stdout.flush
  end
end
