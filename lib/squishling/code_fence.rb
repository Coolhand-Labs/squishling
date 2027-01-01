# frozen_string_literal: true

module Squishling
  # Whether a model's reply may come wrapped in a markdown code fence (```json ... ```). Off unless a level says
  # `code_fence: true` (an escalation step, the class, a squished method, or config.default_code_fence, in that order of
  # precedence): a strict-schema reply is JSON, and a fenced one is a model ignoring the structured-output contract,
  # so by default it is invalid output, retried or escalated like any other. A model or server with no native
  # structured output (an OpenAI-compatible endpoint on structured_output: :json_object or :none) may need it on.
  #
  # The one form tolerated, when on (see .unwrap): optional whitespace, a line holding three backticks and optionally
  # `json`, the JSON, a line holding three backticks, optional whitespace. Nothing else: text before or after the
  # fence, another language tag, or a second fence leaves the reply as it came, and it fails to parse.
  module CodeFence
    # The JSON inside the fence. The body is matched lazily but the closing fence must end the reply, so backticks
    # inside a JSON string are kept, and any text after the closing fence fails the match.
    FENCED = /\A\s*```(?:json)?[ \t]*\r?\n(.*?)\r?\n[ \t]*```\s*\z/m

    # What a class answers about it. Extended onto every class that includes Squishling, next to ClassMethods.
    module ClassMethods
      # The class's (or nearest ancestor's) code_fence setting, nil when none declared it.
      def squishling_code_fence
        squishling_lookup(:@squishling_code_fence)
      end

      private

      # nil leaves the level unset (so the parent's applies); false is stored, to turn an inherited true off.
      def declare_code_fence(value)
        @squishling_code_fence = CodeFence.normalize(value, to_s) unless value.nil?
      end
    end

    module_function

    # One level's value, validated: nil (inherit), true, or false. label names the declaration for the error.
    def normalize(value, label)
      return value if value.nil? || [true, false].include?(value)

      raise ConfigurationError, "#{label} code_fence: must be true or false, got #{value.inspect}"
    end

    # What a call does: the last level that declares a value wins, and no level at all means off.
    def resolve(*layers)
      layers.reverse.find { |layer| !layer.nil? } || false
    end

    # The JSON inside text's code fence, or nil when text isn't exactly one fenced block. text must be valid UTF-8.
    def unwrap(text)
      text[FENCED, 1]
    end
  end
end
