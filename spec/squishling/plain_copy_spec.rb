# frozen_string_literal: true

RSpec.describe Squishling::PlainCopy do
  def copy(value) = described_class.of(value, "Thing#call")

  it "copies Hashes, Arrays, Sets, and Strings all the way down" do
    original = { list: [+"a", { name: +"n" }], set: Set[+"s"], text: +"t" }

    copied = copy(original)
    copied[:list][0] << "!"
    copied[:list][1][:name] << "!"
    copied[:set] << "more"
    copied[:text] << "!"

    expect(original).to eq(list: ["a", { name: "n" }], set: Set["s"], text: "t")
    expect(copied).not_to equal(original)
  end

  it "keeps a frozen String as it is" do
    frozen = "frozen"

    expect(copy(frozen)).to equal(frozen)
  end

  it "shares an object that isn't plain data" do
    model = Struct.new(:name).new(+"n")

    expect(copy({ model: })[:model]).to equal(model)
  end

  it "copies an object reached twice once, so the copy has the same shape" do
    shared = [+"a"]

    copied = copy({ one: shared, two: shared })

    expect(copied[:one]).to equal(copied[:two])
    expect(copied[:one]).not_to equal(shared)
  end

  it "keeps a cycle a cycle" do
    original = { name: "n" }
    original[:self] = original

    copied = copy(original)

    expect(copied[:self]).to equal(copied)
    expect(copied).not_to equal(original)
  end

  it "refuses an input nested past JSON's limit, naming the call and not the value" do
    deep = (1..150).reduce("secret") { |nested, _| [nested] }

    expect { copy(deep) }.to raise_error(Squishling::InputRejectedError) do |error|
      expect(error.message).to include("Thing#call", Squishling::Payload::TOO_DEEP)
      expect(error.message).not_to include("secret")
    end
  end
end
