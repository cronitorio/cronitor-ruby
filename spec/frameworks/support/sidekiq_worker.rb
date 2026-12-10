# frozen_string_literal: true

# Loaded by the Sidekiq CLI (`sidekiq -r`) in spec/frameworks/sidekiq_spec.rb. Requiring cronitor after
# Sidekiq is all an application does; the middleware must register itself.
require 'cronitor'

Sidekiq.configure_server do |config|
  if ENV['CRONITOR_SPEC_ADD_MIDDLEWARE'] == '1'
    config.server_middleware { |chain| chain.add Cronitor::Sidekiq::ServerMiddleware }
  end

  config.on(:startup) do
    chain = config.respond_to?(:server_middleware) ? config.server_middleware : Sidekiq.server_middleware
    $stdout.puts "CRONITOR_SPEC middleware=#{chain.map { |entry| entry.klass.name }.join(',')}"
    $stdout.flush
  end
end

class CronitorSpecFailingWorker
  include Sidekiq::Worker
  sidekiq_options retry: false, queue: 'cronitor_spec'

  def perform(_email)
    raise IOError.new('charge failed in sidekiq')
  ensure
    $stdout.puts 'CRONITOR_SPEC performed CronitorSpecFailingWorker'
    $stdout.flush
  end
end

class CronitorSpecOkWorker
  include Sidekiq::Worker
  sidekiq_options retry: false, queue: 'cronitor_spec'

  def perform
    $stdout.puts 'CRONITOR_SPEC performed CronitorSpecOkWorker'
    $stdout.flush
  end
end

# Captures a message and succeeds. With `tagged` it first writes a tag and a breadcrumb to the scope.
class CronitorSpecNoticeWorker
  include Sidekiq::Worker
  sidekiq_options retry: false, queue: 'cronitor_spec'

  def perform(_email, tagged)
    if tagged
      Cronitor.set_tag('plan', 'pro')
      Cronitor.add_breadcrumb('cart loaded', category: 'shop')
    end
    Cronitor.capture_message(tagged ? 'stock is low' : 'stock is back', level: 'warning')
    $stdout.puts 'CRONITOR_SPEC performed CronitorSpecNoticeWorker'
    $stdout.flush
  end
end
