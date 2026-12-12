# frozen_string_literal: true

lib = File.expand_path('lib', __dir__)
$LOAD_PATH.unshift(lib) unless $LOAD_PATH.include?(lib)
require 'monitorio/version'

Gem::Specification.new do |spec|
  spec.name        = 'monitorio'
  spec.version     = Monitorio::VERSION
  spec.authors     = ['Jeff Byrnes', 'August Flanagan']
  spec.email       = ['thejeffbyrnes@gmail.com', 'august@monitor.io']

  spec.summary     = 'An interface for the Monitorio API'
  spec.description = 'Official Ruby SDK for Monitorio — job monitoring, error tracking, and telemetry.'
  spec.homepage    = 'https://monitor.io'
  spec.license     = 'MIT'

  spec.metadata = {
    'homepage_uri' => 'https://monitor.io',
    'source_code_uri' => 'https://github.com/monitor-io/monitorio-ruby',
    'documentation_uri' => 'https://monitor.io/docs'
  }

  spec.required_ruby_version = '>= 2.5'

  # Only the library, the README and the license. No git call: the gemspec also loads in a copy of
  # the source that is not a git checkout.
  spec.files = Dir.glob(%w[lib/**/*.rb LICENSE.txt README.md], base: __dir__).sort
  spec.bindir        = 'exe'
  spec.executables   = spec.files.grep(%r{^exe/}) { |f| File.basename(f) }
  spec.require_paths = ['lib']

  spec.add_runtime_dependency 'httparty'
  # logger moved from a default gem to a bundled gem in Ruby 4.0.
  spec.add_runtime_dependency 'logger'

  spec.add_development_dependency 'bump', '~> 0.1'
  spec.add_development_dependency 'bundler'
  spec.add_development_dependency 'pry', '~> 0.10'
  spec.add_development_dependency 'rake'
  spec.add_development_dependency 'rspec', '~> 3.3'
  spec.add_development_dependency 'rubocop', '~> 1.8'
  spec.add_development_dependency 'rubocop-rake', '~> 0.5.1'
  spec.add_development_dependency 'rubocop-rspec', '~> 2.1'
  spec.add_development_dependency 'sinatra', '~> 2.0'
  spec.add_development_dependency 'webmock', '~> 3.1'
end
