# frozen_string_literal: true

RSpec.describe Squishling::Adapter::RetryAfter do
  let(:now) { Time.utc(2026, 11, 28, 12, 0, 0) }

  def parse(value) = described_class.parse(value, now:)

  it "reads a number of seconds, whole or fractional, with surrounding space" do
    expect([parse("120"), parse(" 7 "), parse("2.5"), parse("0"), parse(3), parse(1.5)]).to eq([120, 7, 2.5, 0, 3, 1.5])
  end

  it "reads an HTTP date as the seconds from now until it, never less than zero" do
    expect(parse("Sat, 28 Nov 2026 12:01:30 GMT")).to eq(90)
    expect(parse("Sat, 28 Nov 2026 11:00:00 GMT")).to eq(0)
  end

  it "caps a long wait" do
    expect([parse("86400"), parse("Sun, 29 Nov 2026 12:00:00 GMT")]).to eq([described_class::MAX] * 2)
  end

  it "is nil for anything else" do
    [nil, "", "  ", "soon", "-5", "1e3", "NaN", -1, Float::INFINITY, "5 seconds", Object.new].each do |bad|
      expect(parse(bad)).to be_nil, "expected #{bad.inspect} to be unusable"
    end
  end
end
