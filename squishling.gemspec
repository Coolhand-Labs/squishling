# frozen_string_literal: true

require_relative "lib/squishling/version"

Gem::Specification.new do |spec|
  spec.name = "squishling"
  spec.version = Squishling::VERSION
  spec.authors = ["Michael Carroll"]
  spec.email = ["mc@coolhandlabs.com"]

  spec.summary = "Elastic Ruby classes with LLM batteries included: zero-code integrations, graceful error rescue, " \
                 "and code only where it's worth maintaining."
  spec.description = "Squishling makes Ruby classes elastic. Add a squishling to a class and it can send inputs " \
                     "straight to an LLM (OpenAI, Anthropic Claude, Google Gemini, or any provider RubyLLM " \
                     "supports, or any OpenAI-compatible endpoint, or your own adapter) and return " \
                     "strict-schema-validated, typed results: the same type your Ruby code returns. Use it to " \
                     "gracefully maintain fickle integrations, build interfaces for unknown " \
                     "data formats, and rescue production errors by handing the failing call to the LLM with the " \
                     "source class as context. Write Ruby only for the paths where token costs justify " \
                     "maintaining it. Per-input routing, validated retries, and fallbacks for your LLM calls " \
                     "included."
  spec.homepage = "https://github.com/Coolhand-Labs/squishling"
  spec.license = "Apache-2.0"
  spec.required_ruby_version = ">= 3.3"

  spec.metadata["allowed_push_host"] = "https://rubygems.org"

  spec.metadata["homepage_uri"] = spec.homepage
  spec.metadata["source_code_uri"] = "https://github.com/Coolhand-Labs/squishling"
  spec.metadata["changelog_uri"] = "https://github.com/Coolhand-Labs/squishling/blob/main/CHANGELOG.md"
  spec.metadata["documentation_uri"] = "https://github.com/Coolhand-Labs/squishling/tree/main/docs"

  # Ship only what's tracked in git, minus development-only files.
  dev_files = %w[AGENTS.md CLAUDE.md]
  dev_prefixes = %w[bin/ test/ spec/ features/ examples/ site/ assets/
                    .git .claude .idea .rubocop .simplecov .rspec Gemfile]
  spec.files = Dir.chdir(__dir__) do
    `git ls-files -z`.split("\x0").reject do |f|
      File.expand_path(f) == __FILE__ || dev_files.include?(f) || f.start_with?(*dev_prefixes)
    end
  end
  spec.require_paths = ["lib"]

  # json 3.0 is the first release whose parser rejects a duplicate object key by default (see AGENTS.md).
  spec.add_dependency "json", ">= 3.0"
  spec.add_dependency "json_schemer", "~> 2.0"
  spec.add_dependency "schematist", "~> 1.1"

  spec.metadata["rubygems_mfa_required"] = "true"
end
