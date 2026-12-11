# frozen_string_literal: true

module Squishling
  module Adapters
    # Sends requests through RubyLLM (https://rubyllm.com): OpenAI, Anthropic Claude, Google Gemini, AWS Bedrock,
    # OpenRouter, and any other provider it supports. Configure provider API keys in RubyLLM as usual
    # (RubyLLM.configure); transient HTTP failures are retried by RubyLLM itself (RubyLLM.config.max_retries).
    # The ruby_llm gem is loaded when the adapter is built, so Squishling doesn't depend on it. See docs/adapters.md.
    class RubyLLM < Adapter::Base
      MINIMUM_VERSION = Gem::Version.new("2.2")

      # The ruby_llm gem isn't installed (Adapter.detect tells that apart from a gem that is, but too old).
      class MissingGemError < Adapter::MissingGemError; end

      # Raises ConfigurationError when the ruby_llm gem is missing. keep_cause: true keeps RubyLLM's original exception
      # as the #cause of the errors raised for a failed request (its message and response hold the provider's response
      # body); by default #cause is a sanitized stand-in (Adapter::ProviderFailure) with only the class and HTTP status.
      def initialize(keep_cause: false)
        super()
        unless [true, false].include?(keep_cause)
          raise ConfigurationError, "adapter :ruby_llm keep_cause: must be true or false, got #{keep_cause.inspect}"
        end

        @keep_cause = keep_cause
        require "ruby_llm"
        check_version!
        @lib = gem_lib_dir
      rescue LoadError => e
        raise unless e.path == "ruby_llm"

        raise MissingGemError, "adapter :ruby_llm needs the ruby_llm gem; add `gem \"ruby_llm\"` to your Gemfile"
      end

      # One chat on the request's model: the system prompt, the strict output schema, and the params, then the
      # conversation so far replayed, answering its last message. Models missing from RubyLLM's registry (e.g. newly
      # released ones) are only usable when a provider is named, so RubyLLM is told to assume they exist.
      def complete(request)
        chat = build_chat(request)
        response = guarded(request) { replay_and_ask(chat, request) }
        Adapter::Response.new(content: response.content, model: response.model, tokens: tokens_of(response),
          finish_reason: response.finish_reason)
      end

      def judgments?
        true
      end

      # Images go to RubyLLM as attachments: the bytes, or the image's URL.
      def images?
        true
      end

      # What the step's model reads, from RubyLLM's model registry. A model it lists without image input takes no
      # images, and none of the files either (a text-only model), so a call with any is refused before any request.
      # Otherwise it takes every type: the registry is often behind on PDF input, so a model it doesn't list for it is
      # left to the provider, whose refusal (a 400) is a RequestRejectedError. Every type for a model it doesn't know.
      def media_types(step = nil)
        modalities = input_modalities(step)
        return [] if modalities && !modalities.include?("image") && !modalities.include?("pdf")

        [*(Image::MEDIA_TYPES.keys if modalities.nil? || modalities.include?("image")),
         *Document::MEDIA_TYPES.keys]
      end

      # A System One judgment (RubyLLM.judge) on one step. The step's params are sent as provider options.
      # RubyLLM raises ArgumentError for a judgment it can't build (e.g. a model on a provider that takes none, or
      # a provider option its protocol reserves), and a bare RubyLLM::Error without an HTTP response for a provider
      # that doesn't support judgments at all. An ArgumentError from anywhere else (an instrumentation subscriber
      # runs inside the call) is the developer's own and propagates as-is.
      def judge(input, questions:, step:, label:)
        request = judgment_request(label, step)
        guarded(request) do
          ::RubyLLM.judge(input, questions:, provider_options: step.params, **model_options(step.model, step.provider))
        rescue ::RubyLLM::ModelNotFoundError, ::RubyLLM::Error, ArgumentError => e
          raise unless setup_failure?(e)

          raise ConfigurationError, "#{label}: #{e.message}"
        end
      end

      # RubyLLM's instrumentation context (the workflow and its captured context) is carried to the worker threads
      # the way RubyLLM's own concurrent tool calls do it. Unlike those, the threads don't enter the Rails executor:
      # the caller already holds it, and a second share can deadlock against a pending code reload.
      def capture_context
        instrumentation = ::RubyLLM::Support::Instrumentation if defined?(::RubyLLM::Support::Instrumentation)
        return unless instrumentation.respond_to?(:current_workflow) && instrumentation.respond_to?(:capture_context)

        [instrumentation.current_workflow, instrumentation.capture_context]
      end

      def with_context(context, &)
        return yield unless context

        instrumentation = ::RubyLLM::Support::Instrumentation
        instrumentation.with_workflow(context.first) { instrumentation.with_context(context.last, &) }
      end

      private

      # The conversation so far added to the chat, then its last message asked, all inside #guarded: RubyLLM may still
      # fetch an image's URL when it renders the request (for a provider that can't fetch URLs itself), and a failure
      # there is a failed request like any other.
      def replay_and_ask(chat, request)
        *history, last = request.messages
        history.each do |message|
          text, attachments = RubyLLMAttachments.split(message[:content], request.label)
          chat.add_message({ role: message[:role], content: text, attachments: }.compact)
        end
        ask(chat, request, *RubyLLMAttachments.split(last[:content], request.label))
      end

      # RubyLLM checks the request's settings against the provider and model when it renders the request (a caching
      # option, a thinking budget, a schema the provider can't enforce) and raises ArgumentError for one it can't
      # use. That is the developer's setting, so it is a setup mistake rather than a failed request, and a
      # ConfigurationError ends the call instead of being retried or absorbed by squish_fallback. An ArgumentError
      # from anywhere else (an instrumentation subscriber runs inside the call) is the developer's own and
      # propagates as it is.
      def ask(chat, request, content, attachments = nil)
        attachments ? chat.ask(content, with: attachments) : chat.ask(content)
      rescue ArgumentError => e
        raise unless raised_by_ruby_llm?(e)

        cache = ", cache #{request.cache.inspect}" if request.cache && e.message.match?(/cach/i)
        raise configuration_error(request, "RubyLLM rejected the request#{cache} (#{e.message})")
      end

      def tokens_of(response)
        response.tokens ? response.tokens.to_h : {}
      end

      # Whether a failure from RubyLLM.judge is a judgment RubyLLM can't make, rather than a failed request or the
      # developer's own error. (A judgment's other local setup errors, such as an unsupported attachment, are
      # raised through #guarded, which reports them like a request's: see RubyLLMSetupErrors.)
      def setup_failure?(error)
        case error
        when ::RubyLLM::ModelNotFoundError then true
        when ArgumentError then raised_by_ruby_llm?(error)
        else error.instance_of?(::RubyLLM::Error) && error.response.nil?
        end
      end

      def judgment_request(label, step)
        Adapter::Request.new(label:, model: step.model, provider: step.provider, instructions: nil, messages: [],
          schema: nil, params: step.params)
      end

      def build_chat(request)
        chat = ::RubyLLM.chat(**model_options(request.model, request.provider), context: chat_context)
        apply_instructions(chat, request)
        chat.with_schema(request.schema)
        apply_params(chat, request)
        apply_cache(chat, request)
        chat
      rescue ::RubyLLM::ModelNotFoundError, ::RubyLLM::ConfigurationError => e
        raise configuration_error(request, e.message)
      end

      # A copy of RubyLLM's configuration for one chat. By default RubyLLM sends an attachment over a provider's size
      # threshold to that provider's Files API; Squishling sends a call's files with the request, bounded by
      # max_file_bytes, so a file never goes anywhere the call didn't name.
      def chat_context
        ::RubyLLM.context { |config| config.auto_upload_large_files = false }
      end

      # RubyLLM validates some settings locally (e.g. an impossible thinking budget for the model)
      # and raises ArgumentError before any request is sent.
      def apply_params(chat, request)
        params = request.params
        Cache.check_params!(params, request.label)
        rest = params.except(:temperature, :thinking, :max_output_tokens)
        chat.with_temperature(params[:temperature]) if params.key?(:temperature)
        chat.with_max_output_tokens(params[:max_output_tokens]) if params.key?(:max_output_tokens)
        apply_thinking(chat, params[:thinking]) if params.key?(:thinking)
        chat.with_provider_options(rest) if rest.any?
      rescue ArgumentError => e
        raise configuration_error(request, "invalid params #{params.keys.inspect} (#{e.message})")
      end

      # The system prompt. With system-scope caching it carries the cache point (RubyLLM's cache_until_here), so the
      # provider caches the stable prompt and never the per-call data that follows it.
      def apply_instructions(chat, request)
        return chat.with_instructions(request.instructions) unless system_cache?(request)

        begin
          chat.with_instructions(request.instructions, cache_until_here: boundary_options(request.cache))
        rescue ArgumentError => e
          raise configuration_error(request, "invalid cache #{request.cache.inspect} (#{e.message})")
        end
      end

      # Prompt caching is only asked for when the request carries it: off sends no cache controls. RubyLLM checks the
      # options when it renders the request, so an unusable one is reported by #ask. System scope sets no request-wide
      # cache point: the one on the system prompt is all it asks for.
      def apply_cache(chat, request)
        chat.with_caching(Cache.provider_options(request.cache)) if request.cache && !system_cache?(request)
      end

      # RubyLLM's cache_until_here takes true for the provider's default lifetime, or options (only ttl:).
      def boundary_options(cache)
        options = Cache.provider_options(cache)
        options.empty? || options # true is RubyLLM's "the provider's default lifetime"
      end

      def system_cache?(request)
        Cache.scope(request.cache) == :system
      end

      # true: the model's default thinking; false: off; a Hash: { effort:, budget:, display: }.
      def apply_thinking(chat, thinking)
        thinking.is_a?(Hash) ? chat.with_thinking(**thinking) : chat.with_thinking(thinking)
      end

      # Transient HTTP failures are already retried by RubyLLM; anything that still fails is surfaced as an
      # LLMError (a RateLimitError for a 429, with the response's Retry-After as retry_after), which moves on to the
      # next attempt of the escalation (or propagates from the last one), or as a ConfigurationError for a setup
      # mistake (see #http_failure for which statuses are which): escalating or a fallback would otherwise hide it on
      # every call.
      # A provider's or transport's own message never goes into ours: a provider can echo request content or part of
      # an API key in it, and ours reach logs and error trackers.
      # Error trackers report the whole cause chain, and RubyLLM's error message and response hold the provider's
      # response body, so #cause is a sanitized stand-in (class, HTTP status, backtrace); the original is there only
      # with keep_cause: true. RubyLLM's own ConfigurationError, and the errors #build_chat, #apply_params, and #judge
      # convert, are local (they name a missing setting or a bad param and hold no provider response), so they are
      # raised as they are and Ruby sets the original as their #cause (as for the ArgumentError #ask converts). The
      # setup errors in RubyLLMSetupErrors go through #failure_for like any other, with the same sanitized #cause.
      def guarded(request)
        yield
      rescue ::RubyLLM::ConfigurationError => e
        raise configuration_error(request, "#{e.class}: #{e.message}")
      rescue ::RubyLLM::Error, Faraday::Error => e
        raise failure_for(request, e), cause: cause_of(e)
      end

      # Sorted by the HTTP status, not by RubyLLM's error class: RubyLLM's middleware picks a class from the provider's
      # message text on a 400, so a bad parameter whose message happens to say "per day" arrives as a RateLimitError.
      # An error with no response is sorted by its class. The one class honored over the status is RubyLLM's
      # ContextLengthExceededError, since RubyLLM is where its provider's wording for an overlong prompt is known.
      def failure_for(request, error)
        return configuration_error(request, RubyLLMSetupErrors.describe(error)) if RubyLLMSetupErrors.setup?(error)

        via = describe_failure(error)
        return llm_error(request, via) if error.is_a?(::RubyLLM::ContextLengthExceededError)

        status = response_field(error.response, :status) || class_status(error)
        http_failure(request, status:, body: response_field(error.response, :body), via:,
          retry_after: retry_after_of(error.response))
      end

      # The value of the response's Retry-After header (any capitalization), which RubyLLM has already normalized from
      # a provider's other hints (retry-after-ms), or nil. Only the header is read, never the body.
      def retry_after_of(response)
        response_field(response, :headers).to_h.find { |name, _| name.to_s.casecmp?("retry-after") }&.last
      end

      # The status RubyLLM's classes stand for, for an error raised without a response.
      def class_status(error)
        case error
        when ::RubyLLM::UnauthorizedError then 401
        when ::RubyLLM::PaymentRequiredError then 402
        when ::RubyLLM::ForbiddenError then 403
        when ::RubyLLM::BadRequestError then 400
        when ::RubyLLM::RateLimitError then 429
        end
      end

      # The error's class and HTTP status, when it has one, which is all of it that is ours to repeat.
      def describe_failure(error)
        status = status_of(error)
        status ? "#{error.class}, HTTP #{status}" : error.class.to_s
      end

      def status_of(error)
        response_field(error.response, :status)
      end

      def cause_of(error)
        @keep_cause ? error : sanitized_cause(error, status: status_of(error))
      end

      # A field of an error's response, which is a Faraday::Response, or a Hash for a Faraday error.
      def response_field(response, field)
        response.is_a?(Hash) ? response[field] : (response.public_send(field) if response.respond_to?(field))
      end

      def model_options(model, provider)
        options = { model:, provider: }.compact
        options[:assume_model_exists] = true if model && provider && !known_model?(model, provider)
        options
      end

      # The model's input modalities, or nil when they aren't known: no model named, one RubyLLM has no entry for, or
      # an entry that lists none.
      def input_modalities(step)
        return unless step&.model

        input = ::RubyLLM.models.find(step.model, provider: step.provider).modalities.input
        input unless input.empty?
      rescue ::RubyLLM::ModelNotFoundError
        nil
      end

      def known_model?(model, provider)
        ::RubyLLM.models.find(model, provider:)
        true
      rescue ::RubyLLM::ModelNotFoundError
        false
      end

      def raised_by_ruby_llm?(error)
        error.backtrace&.first&.start_with?("#{@lib}/") || false
      end

      # The adapter uses RubyLLM 2.2 APIs (judgments, with_max_output_tokens, Tokens#to_h, and Attachment's mime_type:,
      # which is how an image URL's type reaches RubyLLM without it downloading the URL), and no gemspec pins it.
      def check_version!
        version = Gem.loaded_specs["ruby_llm"]&.version
        return if version.nil? || version >= MINIMUM_VERSION

        raise ConfigurationError, "adapter :ruby_llm needs ruby_llm #{MINIMUM_VERSION} or newer, got #{version}"
      end

      # Where RubyLLM's own code lives, to tell its ArgumentErrors from the developer's (see #judge).
      # It is read from the file that was loaded, which is the path RubyLLM's backtrace frames carry.
      def gem_lib_dir
        entry = $LOADED_FEATURES.find { |feature| feature.end_with?("/lib/ruby_llm.rb") }
        return File.dirname(entry) if entry

        File.join(Gem.loaded_specs.fetch("ruby_llm").full_gem_path, "lib")
      end
    end

    Adapter::Registry.register_built_in(:ruby_llm, RubyLLM)
  end
end
