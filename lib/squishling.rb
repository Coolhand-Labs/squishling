# frozen_string_literal: true

require "json"
require "securerandom"
require "json_schemer"
require "schematist"

require_relative "squishling/version"
require_relative "squishling/errors"
require_relative "squishling/failure_context"
require_relative "squishling/failure_context/key_mask"
require_relative "squishling/configuration"
require_relative "squishling/params"
require_relative "squishling/cache"
require_relative "squishling/named_registry"
require_relative "squishling/secret"
require_relative "squishling/concealed"
require_relative "squishling/image"
require_relative "squishling/document"
require_relative "squishling/attachment"
require_relative "squishling/adapter/error_body"
require_relative "squishling/adapter/retry_after"
require_relative "squishling/adapter"
require_relative "squishling/adapter/candidates"
require_relative "squishling/adapter/override"
require_relative "squishling/adapters/ruby_llm_attachments"
require_relative "squishling/adapters/ruby_llm_setup_errors"
require_relative "squishling/adapters/ruby_llm"
require_relative "squishling/adapters/openai_options"
require_relative "squishling/adapters/openai_transport"
require_relative "squishling/adapters/openai_content"
require_relative "squishling/adapters/openai_compatible"
require_relative "squishling/keyword_hook"
require_relative "squishling/squawk"
require_relative "squishling/outer_loop_agent"
require_relative "squishling/outer_loop_agents/coolhand_experiments"
require_relative "squishling/outer_loop_agents/coolhand_outcomes"
require_relative "squishling/outer_loop_agents/coolhand"
require_relative "squishling/outer_loop_agents/coolhand_request"
require_relative "squishling/outer_loop_agents/coolhand_status"
require_relative "squishling/outer_loop_agents/experiment_payloads"
require_relative "squishling/model_path"
require_relative "squishling/rotation"
require_relative "squishling/harness/option_types"
require_relative "squishling/harness/registry"
require_relative "squishling/harness/base"
require_relative "squishling/harness/escalation"
require_relative "squishling/harness/squishsum"
require_relative "squishling/harness/judged_squishsum"
require_relative "squishling/harness"
require_relative "squishling/result"
require_relative "squishling/field_validation"
require_relative "squishling/integer_values"
require_relative "squishling/schema_strictness"
require_relative "squishling/schema"
require_relative "squishling/schema/comparison"
require_relative "squishling/schema/patterns"
require_relative "squishling/schema/pointer"
require_relative "squishling/schema/redeclaration"
require_relative "squishling/schema/structure"
require_relative "squishling/schema/weak_source"
require_relative "squishling/payload"
require_relative "squishling/payload/normalizer"
require_relative "squishling/plain_copy"
require_relative "squishling/source"
require_relative "squishling/appendices"
require_relative "squishling/guards"
require_relative "squishling/experiment"
require_relative "squishling/experiment/arms"
require_relative "squishling/definition/layering"
require_relative "squishling/definition/apprentice_tags"
require_relative "squishling/experiment/class_methods"
require_relative "squishling/experiment/assignment"
require_relative "squishling/experiment/notices"
require_relative "squishling/experiment/trial"
require_relative "squishling/definition"
require_relative "squishling/budget"
require_relative "squishling/token_count"
require_relative "squishling/llm_client"
require_relative "squishling/output_check"
require_relative "squishling/sanitizer"
require_relative "squishling/run/messages"
require_relative "squishling/run/rejections"
require_relative "squishling/run/reports"
require_relative "squishling/run"
require_relative "squishling/invoker"
require_relative "squishling/hardened_path"
require_relative "squishling/apprentice"
require_relative "squishling/apprentice/shadow"
require_relative "squishling/apprentice/thread_runner"
require_relative "squishling/call_id"
require_relative "squishling/outcomes"
require_relative "squishling/judge"
require_relative "squishling/rescue"
require_relative "squishling/router"
require_relative "squishling/wrapper"
require_relative "squishling/class_methods"
require_relative "squishling/collisions"
require_relative "squishling/class_registry"
require_relative "squishling/verification"
require_relative "squishling/verifier"
require_relative "squishling/verifier/experiment_check"
require_relative "squishling/railtie" if defined?(Rails::Railtie)

# Include Squishling in a class to make it elastic: its squished methods either run their
# implementation or send their inputs through an LLM and return schema-validated results.
module Squishling
  class << self
    def config
      @config ||= Configuration.new
    end

    def configure
      yield config
    end

    # Runs the block with call_id as the id of the first squished call it starts, instead of a generated UUID. The id
    # reaches outer-loop agents (OuterLoopAgent::Call#call_id, and "<call_id>.<n>" as each request_id, which the
    # Coolhand outer-loop agent sends as client_unique_id), squawk metadata and apprentice reports, never the provider.
    # Any other squished call in the block gets a generated id; the first keeps the id even when it only takes the
    # hardened path. Keeping ids unique across blocks is up to the caller. Raises ConfigurationError for an id that
    # isn't a String of 1-250 characters without surrounding whitespace or control or invisible characters. Returns the
    # block's value. The block is given a CallId::Handle: #call_id, and #accepted_request_id, the request whose output
    # the call accepted (requests are numbered as they start, so after a retry it is not always "<call_id>.1"; nil until
    # the call ends, and when it only ran the hardened path or a squish_fallback answered). See
    # docs/outer-loop-agents.md.
    def with_call_id(call_id, &)
      raise ConfigurationError, "with_call_id needs a block" unless block_given?

      CallId.with(call_id, &)
    end

    # Reports what a person did with an apprentice call: the answer they chose (chosen:, a typed result or a Hash of the
    # method's output fields, nil fields for "none of them"). Name the call by exactly one of request_id: (the shadow
    # request that produced the apprentice's result, the apprentice report's metadata[:request_id]) or call_id: (the id
    # you gave the call with with_call_id or a call_id: declaration, so there is nothing to store from the report; it
    # attaches the outcome to the call as a whole, which needs a Coolhand server that resolves a call id). apprentice:
    # is the report's llm:, if you kept it. The Coolhand outer-loop agent sends it as feedback from a person
    # (creator_type "human") with chosen as the revised output, which a comparison of the apprentice and the hardened
    # result trusts as the answer that was right. person: is your own id for them. Report what the person chose, not
    # which side it matched. A no-op without an outer-loop agent that takes outcomes. Returns nil. Raises
    # ConfigurationError for naming neither or both, an id Coolhand can't take, a nil chosen, an answer that isn't plain
    # data (a model, a file, a value that holds itself or nests past 100 levels, NaN) or is over 64KB as JSON, or a
    # person that isn't a String or Integer, or that can't be sent as UTF-8 text of at most 250 characters with no
    # control or invisible characters. chosen and apprentice are the app's own disclosure: report_baseline_output: false
    # doesn't gate them. See docs/apprentice.md.
    def record_outcome(chosen:, request_id: nil, call_id: nil, apprentice: nil, person: nil)
      Outcomes.record(chosen:, request_id:, call_id:, apprentice:, person:)
    end

    def reset_config!
      @config = Configuration.new
    end

    # Forgets the registered harnesses (the built-ins stay), e.g. between specs. Kept apart from reset_config!
    # because harnesses are registered once at boot, and a suite that resets its config between examples
    # shouldn't lose them.
    def reset_harnesses!
      Harness::Registry.reset!
    end

    # Registers a custom harness under a name, usable anywhere a built-in type is (harness: :name, or
    # harness: { type: :name, option: value }, on a class, a method, a squish! call, or config.default_harness).
    # Pass a Harness::Base subclass, or a block that becomes the body of one (see Harness::Base). Registered
    # globally, so do it before the classes that use it load (an initializer). Raises ConfigurationError for a
    # name that is invalid or already taken, including the built-in :escalation, :squishsum, :judged_squishsum.
    def register_harness(name, klass = nil, &)
      Harness::Registry.register(name, klass, &)
    end

    # The names of the harnesses that can be declared: the built-ins, then those registered.
    def harnesses
      Harness.types
    end

    # Registers a custom adapter class (see Adapter::Base) under a name, usable as config.adapter = :name, or
    # config.adapter = { type: :name, option: value } for an adapter whose initialize takes options. To use an adapter
    # without registering it, assign an instance: config.adapter = MyAdapter.new. Raises ConfigurationError for a name
    # that is invalid or already taken, including the built-in :ruby_llm and :openai_compatible.
    def register_adapter(name, klass)
      Adapter::Registry.register(name, klass)
    end

    # The names of the adapters that can be configured: the built-ins, then those registered.
    def adapters
      Adapter::Registry.names
    end

    # Forgets the registered adapters (the built-ins stay), e.g. between specs.
    def reset_adapters!
      Adapter::Registry.reset!
    end

    # Every class that includes Squishling, and each subclass of one, that is loaded and hasn't been replaced by a
    # reload. Classes are held weakly, so listing them doesn't keep reloaded ones alive. In Rails, eager load first
    # (Rails.application.eager_load!) to include classes not yet autoloaded.
    def squished_classes
      ClassRegistry.classes
    end

    # Checks squished classes without making a request: each method's output schema and typed result, its resolved
    # escalation, params, squawk and harness, and the keywords its include_when: and squish_when procs take. Checks
    # the given classes, or every squished_classes when none are given. Returns a Verification::Report listing every
    # problem found (ok? when none).
    def verify(*classes)
      Verifier.new(classes.empty? ? squished_classes : classes.flatten).call
    end

    # Like verify, but raises a VerificationError (a ConfigurationError) naming every problem. For CI and boot checks.
    def verify!(*classes)
      report = verify(*classes)
      raise VerificationError, report unless report.ok?

      report
    end

    def included(base)
      raise ConfigurationError, "Squishling can only be included in a class" unless base.is_a?(Class)

      # A redundant include in a subclass overrides nothing new: the superclass's own methods already won.
      Collisions.check!(base) unless base.superclass&.include?(Squishling)
      base.extend(ClassMethods)
      # `result` is a convenience alias for squishling_result; a class that already has a `result` keeps it.
      base.include(ResultAlias) unless base.method_defined?(:result) || base.private_method_defined?(:result)
      base.send(:squishling_install_wrapper)
    end
  end

  # Build the typed result for the squished method currently executing, validating it against
  # the output schema. Use this from the hardened path so both paths return the same type.
  def squishling_result(*args, **kwargs)
    frame = Router.current_frame(self)
    raise Error, "#{self.class}#squishling_result called outside a squished method" unless frame
    raise ArgumentError, "squishling_result takes one value or keywords, got #{args.size} values" if args.size > 1

    # A value that is false or nil is a result too (a boolean or nullable schema), so test for it being given.
    frame.definition.build_result(args.empty? ? kwargs : args.first, squished: false)
  end

  # Included separately, and only when the class has no `result` of its own, so `result` never shadows an
  # inherited one. A module (not an alias on the class) keeps it out of the class's own source.
  module ResultAlias
    def result(...)
      squishling_result(...)
    end
  end

  # Hand the squished method currently executing to the LLM, e.g. from a `rescue` when the hardened path can't
  # handle this input. Returns the typed result (squished? true, or false when the declared fallback supplied
  # it); return it from the method. The overrides apply to this call only: append_to_purpose adds to (or,
  # with false, replaces) the declared sections, context is sent alongside the declared squish_context,
  # model/escalation (one or the other)/provider/purpose/harness replace the declared ones, and params merge
  # key by key over them. cache: replaces the declared prompt caching setting (false turns it off, see Cache).
  # max_total_output_tokens/max_total_input_tokens cap what the call may spend across all its
  # requests (false lifts a declared cap).
  def squish!(append_to_purpose: nil, context: nil, purpose: nil, model: nil, escalation: nil, provider: nil,
    params: nil, cache: nil, harness: nil, max_total_output_tokens: nil, max_total_input_tokens: nil)
    Router.hand_off(self, { append_to_purpose:, context:, purpose:, model:, escalation:, provider:, params:,
                            cache:, harness:, max_total_output_tokens:, max_total_input_tokens: })
  end
end
