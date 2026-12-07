# frozen_string_literal: true

source "https://rubygems.org"

# Specify your gem's dependencies in squishling.gemspec
gemspec

group :development, :test do
  gem "bundler-audit", "~> 0.9", require: false
  gem "coolhand", "~> 0.14", require: false # examples/coolhand_example.rb and the declarable? parity spec
  gem "exhale", "~> 0.2", require: false
  gem "ostruct", "~> 0.6", require: false # the OpenStruct argument spec; no longer a default gem on Ruby 4.0
  gem "simplecov", require: false
  gem "rake", "~> 13.0"
  gem "rspec", "~> 3.13"
  gem "ruby_llm", "~> 2.2" # the RubyLLM adapter's specs and the live examples; not a runtime dependency
  gem "webmock", "~> 3.42" # the OpenAI-compatible adapter's specs
  gem "rubocop", "~> 1.93"
  gem "rubocop-performance", "~> 1.23", require: false
  gem "rubocop-rspec", "~> 3.11", require: false

  # No Ruby-version-conditional gems here: the committed Gemfile.lock is installed in frozen
  # mode on every Ruby in the CI matrix, so the Gemfile must resolve identically everywhere.
end
