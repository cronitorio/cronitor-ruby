# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'cronitor.gemspec' do
  let(:files) { Gem::Specification.load(File.expand_path('../cronitor.gemspec', __dir__)).files }

  it 'ships every Ruby file under lib' do
    lib_files = Dir.glob('lib/**/*.rb', base: File.expand_path('..', __dir__))

    expect(files).to include('lib/cronitor.rb', 'lib/cronitor/capture.rb', *lib_files)
  end

  it 'ships no development file' do
    expect(files.reject { |file| file.start_with?('lib/') }).to contain_exactly('LICENSE.txt', 'README.md')
  end
end
