# frozen_string_literal: true

# Loaded by the Sidekiq CLI (`sidekiq -r`) in spec/frameworks/sidekiq_spec.rb. Requiring cronitor after
# Sidekiq is all an application does; the middleware must register itself.
require 'cronitor'

Sidekiq.configure_server do |config|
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
  end
end

class CronitorSpecOkWorker
  include Sidekiq::Worker
  sidekiq_options retry: false, queue: 'cronitor_spec'

  def perform; end
end
