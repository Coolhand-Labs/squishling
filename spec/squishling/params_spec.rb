# frozen_string_literal: true

RSpec.describe Squishling::Params do
  let(:base) do
    Class.new do
      include Squishling

      purpose "Extract."
      output_schema { string :value }
    end
  end

  def generation_for(klass, method = :call)
    chats = stub_llm({ "value" => "v" })
    klass.new.public_send(method)
    chats.first.params
  end

  describe "passing params to the adapter" do
    it "sends nothing extra when no params are set" do
      expect(generation_for(base)).to eq({})
    end

    it "sends the portable settings and the provider-specific ones together, for the adapter to translate" do
      base.squishling(params: { temperature: 0.1, thinking: { effort: :low }, top_p: 0.9, max_tokens: 500 })

      expect(generation_for(base)).to eq(temperature: 0.1, thinking: { effort: :low }, top_p: 0.9, max_tokens: 500)
    end

    it "sends max_output_tokens as a portable setting" do
      base.squishling(params: { max_output_tokens: 800 })

      expect(generation_for(base)).to eq(max_output_tokens: 800)
    end

    it "accepts thinking as true (model default), false (off), or options including display" do
      { true => true, false => false, { effort: :high, display: :omitted } => { effort: :high, display: :omitted } }
        .each do |thinking, sent|
          base.squishling(params: { thinking: })
          expect(generation_for(base)).to eq(thinking: sent)
        end
    end

    it "accepts string keys" do
      base.squishling(params: { "temperature" => 0, "thinking" => { "budget" => 1024 } })

      expect(generation_for(base)).to eq(temperature: 0, thinking: { budget: 1024 })
    end
  end

  describe "layering" do
    it "uses the configured defaults" do
      Squishling.configure { |c| c.default_params = { temperature: 0.2 } }

      expect(generation_for(base)).to eq(temperature: 0.2)
    end

    it "lets a class override individual default keys" do
      Squishling.configure { |c| c.default_params = { temperature: 0.2, top_p: 0.5 } }
      base.squishling(params: { temperature: 0 })

      expect(generation_for(base)).to eq(temperature: 0, top_p: 0.5)
    end

    it "lets a method override the class, key by key" do
      base.squishling(params: { temperature: 0.1, top_p: 0.9 })
      base.squish(:creative, params: { temperature: 0.9 }) { string :value }

      expect(generation_for(base, :creative)).to eq(temperature: 0.9, top_p: 0.9)
      expect(generation_for(base)).to eq(temperature: 0.1, top_p: 0.9)
    end

    it "lets a nil value remove an inherited key, falling back to the provider default" do
      base.squishling(params: { temperature: 0.1 })
      base.squish(:luna, model: "gpt-unknown", provider: :openai, params: { temperature: nil }) { string :value }

      expect(generation_for(base, :luna)).to eq({})
    end

    it "merges params down the inheritance chain" do
      base.squishling(params: { temperature: 0.1, top_p: 0.9 })
      child = Class.new(base) { squishling params: { top_p: 0.5 } }

      expect(generation_for(child)).to eq(temperature: 0.1, top_p: 0.5)
      expect(generation_for(base)).to eq(temperature: 0.1, top_p: 0.9)
    end
  end

  describe "validation" do
    it "rejects non-hash params at every level" do
      expect { base.squishling(params: 0.1) }.to raise_error(Squishling::ConfigurationError, /must be a Hash/)
      expect { base.squish(:x, params: [:temperature]) { string :value } }
        .to raise_error(Squishling::ConfigurationError, /must be a Hash/)
      expect { Squishling.configure { |c| c.default_params = nil } }
        .to raise_error(Squishling::ConfigurationError, /default_params must be a Hash/)
    end

    it "reads a key in another encoding as UTF-8, so a UTF-16 spelling of a reserved name is still refused" do
      %w[model response_format].each do |name|
        expect { described_class.normalize({ name.encode("UTF-16LE") => "x" }, "params") }
          .to raise_error(Squishling::ConfigurationError, /#{name} can't be set through params/)
      end
      nested = { "generationConfig".encode("UTF-16LE") => { "tools".encode("UTF-16LE") => [] } }
      expect { described_class.normalize(nested, "params") }
        .to raise_error(Squishling::ConfigurationError, /generationConfig\.tools/)
      expect { Squishling::Cache.check_params!({ "cache_control".encode("UTF-16LE") => {} }, "params") }
        .to raise_error(Squishling::ConfigurationError, /cache_control can't be set through params/)
    end

    it "refuses a nested key that is not a String or Symbol, or can't be read as UTF-8, rather than pass it on" do
      [Object.new, 1, "\xFF".b].each do |key|
        expect { described_class.normalize({ completion_args: { key => 1, top_p: 0.5 } }, "params") }
          .to raise_error(Squishling::ConfigurationError, /params: completion_args: a param key must be/)
      end
      expect(described_class.normalize({ completion_args: { top_p: 0.5, "temperature" => 1 } }, "params"))
        .to include(completion_args: { top_p: 0.5, "temperature" => 1 })
    end

    it "refuses a key that is not a String or Symbol, or can't be read as UTF-8" do
      expect { described_class.normalize({ 1 => "x" }, "params") }
        .to raise_error(Squishling::ConfigurationError, /params: a param key must be a String or Symbol, got Integer/)
      expect { described_class.normalize({ "\xFF".dup.force_encoding("UTF-16LE") => "x" }, "params") }
        .to raise_error(Squishling::ConfigurationError, /params: a param key must be valid in an encoding/)
    end

    it "rejects keys that would override the model, conversation, or strict output format" do
      { model: "x", "response_format" => { type: "text" }, output_config: {}, messages: [], stream: true }
        .each do |key, value|
          expect { base.squishling(params: { key => value }) }
            .to raise_error(Squishling::ConfigurationError, /#{key} can't be set through params/)
        end
    end

    it "leaves cache_control and prompt_cache_key to the adapter: only the RubyLLM adapter acts on cache:" do
      base.squishling(params: { cache_control: { type: "ephemeral" }, prompt_cache_key: "triage" })

      expect(generation_for(base)).to eq(cache_control: { type: "ephemeral" }, prompt_cache_key: "triage")
    end

    it "rejects the legacy function-calling keys, which would turn every reply into a function call" do
      %i[functions function_call].each do |key|
        expect { base.squishling(params: { key => [] }) }
          .to raise_error(Squishling::ConfigurationError, /#{key} can't be set through params/)
      end
    end

    it "checks reserved provider keys without regard to letter case" do
      %i[Tools Response_Format OUTPUTCONFIG].each do |key|
        expect { base.squishling(params: { key => nil }) }
          .to raise_error(Squishling::ConfigurationError, /#{key} can't be set through params/)
      end
    end

    it "reserves Responses conversation and prompt controls and Anthropic's legacy output format" do
      %w[conversation previous_response_id prompt output_format].each do |key|
        expect { base.squishling(params: { key => nil }) }
          .to raise_error(Squishling::ConfigurationError, /#{key} can't be set through params/)
      end
    end

    it "checks the spelling of both the container and each nested key" do
      { GenerationConfig: "ResponseMimeType", GENERATION_CONFIG: "RESPONSE_SCHEMA", Completion_Args: "Tools" }
        .each do |container, key|
        expect { base.squishling(params: { container => { key => nil } }) }
          .to raise_error(Squishling::ConfigurationError, /#{container}\.#{key} can't be set through params/)
      end
    end

    it "checks string keys, including nested ones, without regard to letter case" do
      expect { base.squishling(params: { "Tools" => nil }) }
        .to raise_error(Squishling::ConfigurationError, /Tools can't be set through params/)
      expect { base.squishling(params: { "GenerationConfig" => { "ResponseMimeType" => "application/json" } }) }
        .to raise_error(Squishling::ConfigurationError, /GenerationConfig\.ResponseMimeType can't be set/)
    end

    it "requires a differently spelled container to be a Hash" do
      expect { base.squishling(params: { GenerationConfig: "x" }) }
        .to raise_error(Squishling::ConfigurationError, /GenerationConfig must be a Hash, got String/)
    end

    it "checks and snapshots each spelling of a container separately" do
      first = { topK: 5 }
      second = { "topP" => 0.5 }
      base.squishling(params: { generationConfig: first, GenerationConfig: second })
      first.clear
      second.clear

      expect(generation_for(base)).to eq(generationConfig: { topK: 5 }, GenerationConfig: { "topP" => 0.5 })
      expect { base.squishling(params: { generationConfig: { topK: 5 }, GenerationConfig: { Tools: [] } }) }
        .to raise_error(Squishling::ConfigurationError, /GenerationConfig\.Tools can't be set/)
    end

    it "preserves the spelling of allowed provider options and snapshots recognized containers" do
      options = { "topK" => 5 }
      base.squishling(params: { GenerationConfig: options, prompt_cache_key: "triage" })
      options.clear

      expect(generation_for(base)).to eq(GenerationConfig: { "topK" => 5 }, prompt_cache_key: "triage")
    end

    it "passes Bedrock's additional model settings through" do
      fields = { top_k: 5 }
      base.squishling(params: { additionalModelRequestFields: fields })

      expect(generation_for(base)).to eq(additionalModelRequestFields: fields)
    end

    it "rejects Perplexity's preset, which would swap the preset (its model and instructions) the method runs with" do
      expect { base.squishling(params: { preset: "pro-search" }) }
        .to raise_error(Squishling::ConfigurationError, /preset can't be set through params/)
      expect { base.squishling(params: { "preset" => "pro-search" }) }
        .to raise_error(Squishling::ConfigurationError, /preset can't be set through params/)
    end

    it "rejects the camelCase and plural request keys of the Gemini, Bedrock Converse, and Mistral protocols" do
      %i[systemInstruction cachedContent cached_content toolConfig tool_config outputConfig inputs].each do |key|
        expect { base.squishling(params: { key => {} }) }
          .to raise_error(Squishling::ConfigurationError, /#{key} can't be set through params/)
      end
    end

    it "allows provider-specific nested config such as Gemini's generationConfig" do
      base.squishling(params: { generationConfig: { topK: 5 } })

      expect(generation_for(base)).to eq(generationConfig: { topK: 5 })
    end

    # Written out, not read from the constants, so deleting a key from RESERVED_KEYS fails here.
    it "rejects every top-level request key an adapter or protocol owns" do
      %w[
        model messages input inputs instructions contents system system_instruction systemInstruction cachedContent
        cached_content stream stream_options store include response_format text output_config outputConfig tools
        tool_choice toolConfig tool_config schema functions function_call
      ].each do |key|
        [key.to_sym, key].each do |spelling|
          expect { base.squishling(params: { spelling => 1 }) }
            .to raise_error(Squishling::ConfigurationError, /#{key} can't be set through params/)
        end
      end
    end

    it "rejects the structured-output and tool keys of Gemini's, Interactions', and Mistral's nested containers" do
      gemini = %w[responseMimeType response_mime_type responseSchema response_schema responseJsonSchema
                  response_json_schema response_format tools tool_choice toolConfig tool_config]
      { generationConfig: gemini, generation_config: gemini, completion_args: %w[response_format tools tool_choice] }
        .each do |container, keys|
        keys.each do |key|
          expect { base.squishling(params: { container => { key => 1 } }) }
            .to raise_error(Squishling::ConfigurationError, /#{container}\.#{key} can't be set through params/)
        end
      end
    end

    it "rejects every reserved nested key inside each allowed container, as symbols or strings" do
      Squishling::Params::NESTED_RESERVED_KEYS.each do |container, reserved|
        reserved.each do |key|
          [{ container => { key => 1, top_p: 0.5 } }, { container.to_s => { key.to_s => 1 } }].each do |params|
            expect { base.squishling(params:) }
              .to raise_error(Squishling::ConfigurationError, /#{container}\.#{key} can't be set through params/)
          end
        end
      end
    end

    it "rejects a reserved nested key even when its value is nil" do
      expect { base.squishling(params: { generationConfig: { responseMimeType: nil } }) }
        .to raise_error(Squishling::ConfigurationError, /generationConfig\.responseMimeType/)
    end

    it "rejects a non-Hash container, which would replace the one that carries the strict format" do
      ["x", [], 5].each do |value|
        expect { base.squishling(params: { generationConfig: value }) }
          .to raise_error(Squishling::ConfigurationError, /generationConfig must be a Hash/)
      end
    end

    it "freezes validated containers so they can't be mutated after the check" do
      container = { topK: 5 }
      params = described_class.normalize({ generationConfig: container }, "params")

      expect(params[:generationConfig]).to be_frozen
      expect { params[:generationConfig][:responseMimeType] = "text/plain" }.to raise_error(FrozenError)
      expect(container).not_to be_frozen
    end

    it "applies the nested check to default_params and method params too" do
      expect { Squishling.configure { |c| c.default_params = { generationConfig: { responseSchema: {} } } } }
        .to raise_error(Squishling::ConfigurationError, /generationConfig\.responseSchema/)
      expect { base.squish(:x, params: { completion_args: { tools: [] } }) { string :value } }
        .to raise_error(Squishling::ConfigurationError, /completion_args\.tools/)
    end

    it "still allows other settings in those containers, and nil to unset one" do
      base.squishling(params: { generationConfig: { topK: 5, topP: 0.9 }, completion_args: { top_p: 0.5 } })
      expect(generation_for(base)).to eq(generationConfig: { topK: 5, topP: 0.9 }, completion_args: { top_p: 0.5 })

      base.squish(:plain, params: { generationConfig: nil, completion_args: nil }) { string :value }
      expect(generation_for(base, :plain)).to eq({})
    end

    it "rejects a malformed thinking value" do
      [:low, {}, { level: :low }, { effort: nil }].each do |thinking|
        expect { base.squishling(params: { thinking: }) }
          .to raise_error(Squishling::ConfigurationError, /thinking must be true, false, or a Hash/)
      end
    end
  end
end
