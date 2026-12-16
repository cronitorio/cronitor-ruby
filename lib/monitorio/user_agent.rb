# frozen_string_literal: true

require 'rbconfig'

module Monitorio
  # monitorio-ruby/<version> (ruby/<ruby-version>; <os>/<arch>)
  USER_AGENT = begin
    os = case RbConfig::CONFIG['host_os'].to_s
         when /darwin/ then 'darwin'
         when /linux/ then 'linux'
         when /mswin|mingw|cygwin/ then 'windows'
         else RbConfig::CONFIG['host_os'].to_s.downcase
         end
    arch = RbConfig::CONFIG['host_cpu'].to_s
    arch = 'x86_64' if %w[amd64 x64].include?(arch)
    platform = [os, arch].reject(&:empty?).join('/')
    runtime = ["ruby/#{RUBY_VERSION}", platform].reject(&:empty?).join('; ')
    "monitorio-ruby/#{VERSION} (#{runtime})"
  end.freeze
end
