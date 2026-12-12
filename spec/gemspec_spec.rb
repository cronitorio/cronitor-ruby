# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'monitorio.gemspec' do
  let(:spec) { Gem::Specification.load(File.expand_path('../monitorio.gemspec', __dir__)) }
  let(:files) { spec.files }

  it 'defines the monitorio gem metadata' do
    expect([spec.name, spec.version.to_s, spec.homepage]).to eq(['monitorio', Monitorio::VERSION, 'https://monitor.io'])
  end

  it 'ships every Ruby file under lib' do
    lib_files = Dir.glob('lib/**/*.rb', base: File.expand_path('..', __dir__))

    expect(files).to include('lib/monitorio.rb', 'lib/monitorio/capture.rb', *lib_files)
  end

  it 'ships no development file' do
    expect(files.reject { |file| file.start_with?('lib/') }).to contain_exactly('LICENSE.txt', 'README.md')
  end
end
