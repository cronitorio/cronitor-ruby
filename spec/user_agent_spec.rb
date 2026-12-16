# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Monitorio::USER_AGENT' do
  it 'is monitorio-ruby/<version> (ruby/<version>; <os>/<arch>)' do
    expect(Monitorio::USER_AGENT).to match(
      %r{\Amonitorio-ruby/#{Regexp.escape(Monitorio::VERSION)} \(ruby/[^;]+; [a-z]+/[A-Za-z0-9_]+\)\z}
    )
  end
end
