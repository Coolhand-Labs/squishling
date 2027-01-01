# frozen_string_literal: true

RSpec.describe Squishling::Schema::Pointer do
  it "reads a local reference's tokens, unescaped and form-decoded as json_schemer does" do
    expect(described_class.tokens("#/$defs/a~1b~0c")).to eq(["$defs", "a/b~c"])
    expect(described_class.tokens("#/a+b/%C3%A9")).to eq(["a b", "\u00e9"])
    expect(described_class.tokens("#/a//")).to eq(["a", "", ""])
  end

  it "reads no other reference, and no malformed one" do
    expect(described_class.tokens("#")).to be_nil
    expect(described_class.tokens("#anchor")).to be_nil
    expect(described_class.tokens("https://example.com/#/a")).to be_nil
    expect(described_class.tokens(nil)).to be_nil
    expect(described_class.tokens("#/%zz%")).to be_nil
  end

  it "finds the node its tokens lead to, through Hashes and Arrays, or nil" do
    root = { "a" => [{ "b" => 1 }] }

    expect(described_class.dig(root, %w[a 0 b])).to eq(1)
    expect(described_class.dig(root, %w[a 1 b])).to be_nil
    expect(described_class.dig(root, %w[a x])).to be_nil
    expect(described_class.dig(root, %w[z y])).to be_nil
  end
end
