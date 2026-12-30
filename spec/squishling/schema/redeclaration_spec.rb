# frozen_string_literal: true

RSpec.describe Squishling::Schema::Redeclaration do
  # The method's schema with an output_schema_override's fields in it, as a challenger's call uses it.
  def override(own, &)
    own = Squishling::Schema.for(own) if own.is_a?(Hash)
    own.with_overrides(Squishling::FieldValidation.create(&), "Triage#call")
  end

  def schema(&) = Squishling::Schema.for(Squishling::FieldValidation.create(&))

  let(:levels) do
    schema do
      define(:level) { string enum: %w[low high] }
      array :levels, of: :level
      array :history, of: :level
    end
  end

  it "sends and checks the redeclared definition, for the redeclared field alone" do
    changed = override(levels) do
      define(:level) { string enum: %w[low high urgent] }
      array :levels, of: :level
    end

    expect(changed.validate({ "levels" => ["urgent"], "history" => ["low"] })).to be_empty
    expect(changed.validate({ "levels" => ["low"], "history" => ["urgent"] })).to contain_exactly(%r{/history/0})
    expect(changed.llm_schema["schema"]["$defs"]).to eq(
      "level" => { "type" => "string", "enum" => %w[low high] },
      "level_redeclared" => { "type" => "string", "enum" => %w[low high urgent] }
    )
    expect(levels.json_schema["$defs"].keys).to eq(["level"])
  end

  it "adds no second definition when the redeclared one says the same" do
    changed = override(levels) do
      define(:level) { string enum: %w[low high] }
      array :levels, of: :level, description: "Now described."
    end

    expect(changed.json_schema["$defs"]).to eq(levels.json_schema["$defs"])
    expect(changed.json_schema.dig("properties", "levels")).to include("description" => "Now described.",
      "items" => { "$ref" => "#/$defs/level" })
  end

  it "keeps the name of a definition the method doesn't have, and picks a free one otherwise" do
    own = schema do
      define(:level) { string enum: %w[low] }
      define(:level_redeclared) { string enum: %w[mid] }
      array :levels, of: :level
      array(:tags) { string }
    end
    changed = override(own) do
      define(:level) { string enum: %w[high] }
      define(:tag) { string min_length: 2 }
      array :levels, of: :level
      array :tags, of: :tag
    end

    expect(changed.json_schema["$defs"].keys).to eq(%w[level level_redeclared level_redeclared_ tag])
    expect(changed.validate({ "levels" => ["high"], "tags" => ["ab"] })).to be_empty
    expect(changed.validate({ "levels" => ["mid"], "tags" => ["a"] }).size).to eq(2)
  end

  it "doesn't take the name of another definition the challenger declares" do
    changed = override(levels) do
      define(:level) { string enum: %w[urgent] }
      define(:level_redeclared) { string enum: %w[late] }
      array :levels, of: :level
      array :history, of: :level_redeclared
    end

    expect(changed.validate({ "levels" => ["urgent"], "history" => ["late"] })).to be_empty
    expect(changed.validate({ "levels" => ["late"], "history" => ["urgent"] }).size).to eq(2)
  end

  it "adds no $defs for an override without definitions" do
    own = schema { string :level }

    expect(override(own) { string :level, enum: %w[low] }.json_schema).not_to have_key("$defs")
  end

  it "follows a definition in a union" do
    own = schema do
      define(:level) { string enum: %w[low] }
      any_of(:level) do
        object of: :level
        null
      end
    end
    changed = override(own) do
      define(:level) { string enum: %w[high] }
      any_of(:level) do
        object of: :level
        null
      end
    end

    expect([{ "level" => "high" }, { "level" => nil }].flat_map { |data| changed.validate(data) }).to be_empty
    expect(changed.validate({ "level" => "low" })).not_to be_empty
  end

  it "follows a definition that reaches the changed one through another" do
    own = schema do
      define(:level) { string enum: %w[low high] }
      define(:item) { object(:rating) { object :level, of: :level } }
      array :items, of: :item
      object :first, of: :item, description: "The first."
    end
    changed = override(own) do
      define(:level) { string enum: %w[urgent] }
      define(:item) { object(:rating) { object :level, of: :level } }
      array :items, of: :item
    end
    item = ->(level) { { "rating" => { "level" => level } } }

    expect(changed.validate({ "items" => [item["urgent"]], "first" => item["low"] })).to be_empty
    expect(changed.validate({ "items" => [item["low"]], "first" => item["urgent"] }).size).to eq(2)
  end

  it "keeps a reference to the whole schema, with the changed definition in reach" do
    own = schema do
      define(:level) { string enum: %w[low] }
      object :level, of: :level
      array :parts, of: :root
    end
    changed = override(own) do
      define(:level) { string enum: %w[high] }
      object :level, of: :level
      array :parts, of: :root, description: "The parts."
    end
    ticket = ->(level) { { "level" => "high", "parts" => [{ "level" => level, "parts" => [] }] } }

    expect(changed.validate(ticket["high"])).to be_empty
    expect(changed.validate(ticket["low"])).not_to be_empty
  end

  it "renames references inside a definition's own conditionals" do
    own = schema do
      define(:reason) { string }
      object :refund do
        string :status
        object :reason, of: :reason
      end
    end
    changed = override(own) do
      define(:reason) { string min_length: 3 }
      object :refund do
        string :status
        object :reason, of: :reason
        given(status: "rejected") { object :reason, of: :reason }
      end
    end

    refund = changed.json_schema.dig("properties", "refund")
    expect(refund.dig("then", "properties", "reason")).to eq("$ref" => "#/$defs/reason_redeclared")
    expect(changed.validate({ "refund" => { "status" => "rejected", "reason" => "no" } })).not_to be_empty
  end

  it "leaves a field named $ref, and literal data, as they are" do
    own = schema do
      define(:level) { string enum: %w[low] }
      object :link do
        string :$ref
        object :level, of: :level
      end
    end
    literal = { "$ref" => "#/$defs/level", "level" => "high" }
    changed = override(own) do
      define(:level) { string enum: %w[high] }
      object :link, default: literal do
        string :$ref, enum: ["#/$defs/level"]
        object :level, of: :level
      end
    end

    expect(changed.json_schema.dig("properties", "link", "default")).to eq(literal)
    expect(changed.validate({ "link" => { "$ref" => "#/$defs/level", "level" => "high" } })).to be_empty
    expect(changed.validate({ "link" => { "$ref" => "#/$defs/level", "level" => "low" } })).not_to be_empty
  end

  it "takes a field that is inline on one side and shared on the other, when the type is the same" do
    inline = schema { array(:levels) { string enum: %w[low high] } }
    shared = override(inline) do
      define(:level) { string enum: %w[urgent] }
      array :levels, of: :level
    end
    back = override(levels) { array(:levels) { string enum: %w[urgent] } }

    expect(shared.validate({ "levels" => ["urgent"] })).to be_empty
    expect(back.validate({ "levels" => ["urgent"], "history" => ["low"] })).to be_empty
  end

  it "takes a raw schema's definitions, one that only points at another included" do
    own = { type: "object", properties: { level: { "$ref" => "#/$defs/level" } }, required: ["level"],
            additionalProperties: false,
            "$defs" => { level: { "$ref" => "#/$defs/urgency" }, urgency: { type: "string", enum: ["low"] } } }
    changed = override(own) do
      define(:level) { string enum: %w[high] }
      object :level, of: :level
    end

    expect(changed.validate({ "level" => "high" })).to be_empty
    expect(changed.validate({ "level" => "low" })).not_to be_empty
  end

  {
    "a definition of another type" => proc do
      define(:level) { integer }
      array :levels, of: :level
    end,
    "a definition with another field" => proc do
      define(:level) { string :name }
      array :levels, of: :level
    end,
    "a reference to the whole schema" => proc { array :levels, of: :root }
  }.each do |what, fields|
    it "refuses #{what}" do
      expect { override(levels, &fields) }
        .to raise_error(Squishling::ConfigurationError, /Triage#call output_schema_override: levels must keep its type/)
    end
  end

  it "refuses a finite field in place of a recursive one" do
    node = { type: "object", properties: { children: { type: "array", items: { "$ref" => "#/$defs/node" } } },
             required: ["children"], additionalProperties: false }
    own = { type: "object", properties: { tree: { "$ref" => "#/$defs/node" } }, required: ["tree"],
            additionalProperties: false, "$defs" => { node: } }

    expect do
      override(own) do
        define(:node) { array(:children) { object { array(:children) { string } } } }
        object :tree, of: :node
      end
    end.to raise_error(Squishling::ConfigurationError, /tree must keep its type/)
  end

  it "refuses a type change behind a described reference" do
    own = schema do
      define(:item) { string :name }
      object :first, of: :item, description: "The first."
    end

    expect do
      override(own) do
        define(:item) { integer :name }
        object :first, of: :item, description: "The first."
      end
    end.to raise_error(Squishling::ConfigurationError, /first must keep its type/)
  end

  it "tells apart definitions that differ only behind a described reference" do
    own = schema do
      define(:level) { string enum: %w[low] }
      define(:item) { object :level, of: :level, description: "How urgent." }
      object :first, of: :item
    end
    changed = override(own) do
      define(:level) { string enum: %w[high] }
      define(:item) { object :level, of: :level, description: "How urgent." }
      object :first, of: :item
    end

    expect(changed.validate({ "first" => { "level" => "high" } })).to be_empty
    expect(changed.validate({ "first" => { "level" => "low" } })).not_to be_empty
  end

  it "keeps a new description beside a definition's reference" do
    own = schema do
      define(:level) { string enum: %w[low] }
      define(:item) { object :level, of: :level, description: "How urgent." }
      object :first, of: :item
    end
    changed = override(own) do
      define(:level) { string enum: %w[low] }
      define(:item) { object :level, of: :level, description: "How late." }
      object :first, of: :item
    end

    expect(changed.json_schema["$defs"].keys).to eq(%w[level item item_redeclared])
    expect(changed.json_schema.dig("$defs", "item_redeclared", "properties", "level", "description")).to eq("How late.")
  end

  # Schematist refuses a definition that leads back to itself, but doesn't see it when the name is a String.
  it "reads recursive definitions, changed or not" do
    tree = lambda do |limit, text|
      proc do
        define("node") do
          string :name, max_length: limit
          array :children, of: :node
        end
        object :tree, of: :node, description: text
      end
    end
    own = schema(&tree[5, "The tree."])
    data = { "tree" => { "name" => "a", "children" => [{ "name" => "abcd", "children" => [] }] } }

    changed = override(own, &tree[3, "The tree."])
    expect(changed.validate(data)).to contain_exactly(%r{/tree/children/0/name})
    expect(own.validate(data)).to be_empty
    expect(override(own, &tree[5, "Another."]).json_schema["$defs"].keys).to eq(["node"])
  end

  it "isn't caught by a raw schema's definitions that only point at each other" do
    own = { type: "object", properties: { level: { type: "string" } }, required: ["level"],
            additionalProperties: false, "$defs" => { a: { "$ref" => "#/$defs/b" }, b: { "$ref" => "#/$defs/a" } } }
    changed = override(own) do
      define(:a) { string enum: %w[high] }
      string :level, enum: %w[low]
    end

    expect(changed.validate({ "level" => "low" })).to be_empty
  end

  it "adds only the definitions that the redeclared fields use" do
    own = schema do
      define(:level) { string enum: %w[low] }
      array :levels, of: :level
      string :note
    end
    changed = override(own) do
      define(:level) { string enum: %w[high] }
      string :note, description: "A note."
    end

    expect(changed.json_schema["$defs"]).to eq(own.json_schema["$defs"])
  end

  it "follows a reference into a definition, and one to an escaped name" do
    fields = lambda do |level|
      proc do
        define(:item) { object(:kinds) { array(:levels) { string enum: [level] } } }
        define(:"a b~c") { string enum: [level] }
        raw :level, { "$ref" => "#/$defs/item/properties/kinds/properties/levels/items" }
        raw :other, { "$ref" => "#/$defs/a%20b~0c" }
      end
    end
    changed = override(schema(&fields["low"]), &fields["high"])

    expect(changed.validate({ "level" => "high", "other" => "high" })).to be_empty
    expect(changed.validate({ "level" => "low", "other" => "low" }).size).to eq(2)
  end

  it "refuses a type change behind a reference into a definition" do
    fields = lambda do |type|
      proc do
        define(:item) { any_of(:level) { [send(type), null] } }
        raw :level, { "$ref" => "#/$defs/item/properties/level/anyOf/0" }
      end
    end

    expect { override(schema(&fields[:string]), &fields[:integer]) }
      .to raise_error(Squishling::ConfigurationError, /level must keep its type/)
  end

  it "refuses a type change behind a reference into a definition's conditional" do
    fields = lambda do |type|
      proc do
        define(:item) do
          string :status
          given(status: "late") { send(type, :level) }
        end
        raw :level, { "$ref" => "#/$defs/item/then/properties/level" }
      end
    end

    expect { override(schema(&fields[:string]), &fields[:integer]) }
      .to raise_error(Squishling::ConfigurationError, /level must keep its type/)
  end

  it "tells a field apart from a definition of the same name" do
    fields = lambda do |level|
      proc do
        define(:level) { string enum: [level] }
        string :level, enum: %w[any]
        raw :same, { "$ref" => "#/properties/level" }
        array :levels, of: :level
      end
    end
    changed = override(schema(&fields["low"]), &fields["high"])

    expect(changed.validate({ "level" => "any", "same" => "any", "levels" => ["high"] })).to be_empty
    expect(changed.json_schema.dig("properties", "same")).to eq("$ref" => "#/properties/level")
  end

  describe "with an anchor in a definition, which would name two places once the definition changed" do
    def anchored(level, reference)
      proc do
        define(:item) do
          any_of(:rating) do
            object do
              anchor "rating"
              string :level, enum: [level]
            end
            null
          end
        end
        raw :first, { "$ref" => reference }
      end
    end

    ["#/$defs/item", "#rating"].each do |reference|
      it "refuses a change, and takes the definition unchanged, through #{reference}" do
        own = schema(&anchored("low", reference))

        expect { override(own, &anchored("high", reference)) }
          .to raise_error(Squishling::ConfigurationError, /the definition item can't change, .* its \$anchor/)
        expect(override(own, &anchored("low", reference)).json_schema["$defs"].keys).to eq(["item"])
      end
    end

    it "adds nothing for a changed definition that no redeclared field uses" do
      fields = lambda do |level|
        proc do
          define(:item) do
            anchor "item"
            string :level, enum: [level]
          end
          define(:other) do
            anchor "other"
            string :name
          end
          array :parts, of: :root
        end
      end
      plain = lambda do |level|
        proc do
          define(:level) { string enum: [level] }
          define(:other) do
            anchor "other"
            string :name
          end
          raw :first, { "$ref" => "#other" }
        end
      end

      expect(override(schema(&fields["low"]), &fields["high"]).json_schema["$defs"].keys).to eq(%w[item other])
      expect(override(schema(&plain["low"]), &plain["high"]).json_schema["$defs"].keys).to eq(%w[level other])
    end

    it "takes a field that is only named so" do
      fields = lambda do |level|
        proc do
          define(:item) { string :$anchor, enum: [level] }
          object :first, of: :item
        end
      end
      changed = override(schema(&fields["low"]), &fields["high"])

      expect(changed.validate({ "first" => { "$anchor" => "high" } })).to be_empty
    end

    describe "reached by a $dynamicRef" do
      def dynamic(level)
        proc do
          define(:item) do
            dynamic_anchor "item"
            string :level, enum: [level]
          end
          raw :first, { "$dynamicRef" => "#item" }
        end
      end

      it "refuses a change to a definition with a $dynamicAnchor, and takes it unchanged" do
        own = schema(&dynamic("low"))

        expect { override(own, &dynamic("high")) }
          .to raise_error(Squishling::ConfigurationError, /the definition item can't change, .* its .*\$dynamicAnchor/)
        expect(override(own, &dynamic("low")).json_schema["$defs"].keys).to eq(["item"])
      end
    end
  end
end
