# frozen_string_literal: true

source 'https://rubygems.org'

# Workato's runtime executes connector code on Ruby 3.3.6.
# The workato-connector-sdk gem itself requires Ruby >= 2.7.6, so any
# interpreter in that range can run the local test suite, but prefer 3.3.6
# to match production behaviour exactly.
ruby '>= 2.7.6'

# Provides the `workato` CLI (exec, generate, push) plus the SDK runtime
# stubs used by the specs.
gem 'workato-connector-sdk', '~> 1.3'

group :development, :test do
  gem 'rspec', '~> 3.0'
  gem 'rubocop', require: false
  gem 'vcr'
  gem 'webmock'
end
