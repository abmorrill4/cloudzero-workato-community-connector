# frozen_string_literal: true

source 'https://rubygems.org'

# Workato's runtime executes connector code on Ruby 3.3.6; prefer 3.3.6
# locally to match production behaviour exactly.
#
# The workato-connector-sdk gem itself only requires Ruby >= 2.7.6, and the
# connector.rb hash runs on Workato's platform interpreter, not on this one.
# The floor below is purely a DEVELOPMENT TOOLCHAIN constraint from the resolved
# lockfile. Two gems drive it:
#   activesupport 8.0.5.1  required_ruby_version >= 3.2.0
#   parallel      2.1.0    required_ruby_version >= 3.3   <- the binding one
# parallel arrives via rubocop (rubocop -> parallel >= 1.10), so a lint tool
# sets the floor. 3.3 is therefore the lowest interpreter on which
# `bundle install` can actually succeed against this lockfile -- verified by
# resolving every locked gemspec's required_ruby_version, not by assumption.
# To support 3.2 again, pin `parallel` below 2.0 and re-resolve.
ruby '>= 3.3'

# Provides the `workato` CLI (exec, generate, push) plus the SDK runtime
# stubs used by the specs.
gem 'workato-connector-sdk', '~> 1.3'

group :development, :test do
  gem 'rspec', '~> 3.0'
  gem 'rubocop', require: false
  gem 'vcr'
  gem 'webmock'
end
