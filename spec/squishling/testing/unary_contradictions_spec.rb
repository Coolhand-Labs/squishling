# frozen_string_literal: true

require "squishling/testing"

RSpec.describe Squishling::Testing::UnaryContradictions do
  it "returns the first contradictory row pair per candidate" do
    rows = [[{ "/a" => 0, "/b" => 1 }, "x"], [{ "/a" => 0, "/b" => 2 }, "y"],
            [{ "/a" => 0, "/b" => 1 }, "z"]]

    expect(described_class.find(rows, candidates: %w[/a /b])).to eq("/a" => [0, 1], "/b" => [0, 2])
  end

  it "leaves consistent candidates and empty evidence unclassified" do
    rows = [[{ "/a" => nil }, false], [{ "/a" => nil }, false], [{ "/a" => true }, nil]]

    expect(described_class.find(rows, candidates: ["/a"])).to eq({})
    expect(described_class.find([], candidates: ["/a"])).to eq({})
  end

  it "uses strict value equality and distinguishes absent from null" do
    rows = [[{ "/a" => 1 }, 1], [{ "/a" => 1.0 }, 0], [{ "/a" => 1 }, 1.0]]

    expect(described_class.find(rows, candidates: ["/a"])).to eq("/a" => [0, 2])
    expect { described_class.find([[{}, nil]], candidates: ["/a"]) }.to raise_error(KeyError)
  end

  it "agrees with pairwise comparison over every two-input Boolean truth table" do
    candidates = %w[/a /b]
    inputs = [false, true].repeated_permutation(2).to_a
    [false, true].repeated_permutation(4).each do |outputs|
      rows = inputs.zip(outputs).map { |(a, b), y| [{ "/a" => a, "/b" => b }, y] }
      expected = candidates.select do |pointer|
        rows.combination(2).any? { |(x, y), (u, v)| x.fetch(pointer).eql?(u.fetch(pointer)) && !y.eql?(v) }
      end
      expect(described_class.find(rows, candidates: candidates).keys).to eq(expected)
    end
  end
end
