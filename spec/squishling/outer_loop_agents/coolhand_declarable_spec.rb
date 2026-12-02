# frozen_string_literal: true

require "json"
require "open3"
require "rbconfig"
require "tempfile"

# Coolhand's key rule isn't public API, so the Coolhand outer-loop agent keeps a copy (#declarable?). This holds it
# to the real gem's rule, so a tightening in Coolhand fails here instead of breaking a call.
RSpec.describe Squishling::OuterLoopAgents::Coolhand, "#declarable?" do
  # Asks the real gem in a child process, so it never becomes the Coolhand constant of this one (which would change
  # which outer-loop agent the other specs resolve).
  def coolhand_verdicts(keys)
    Tempfile.create("coolhand-verdicts") do |out|
      script = 'require "coolhand"; require "json"; keys = Marshal.load($stdin.binmode.read); ' \
               "File.write(ARGV.first, JSON.generate(keys.map { |key| Coolhand::DeclaredContext.valid_key?(key) }))"
      _, error, status = Open3.capture3(RbConfig.ruby, "-e", script, out.path,
        stdin_data: Marshal.dump(keys), binmode: true)
      raise "the coolhand gem couldn't check the keys: #{error}" unless status.success?

      JSON.parse(File.read(out.path))
    end
  end

  def coolhand_installed?
    Gem::Specification.find_by_name("coolhand")
    true
  rescue Gem::MissingSpecError
    false
  end

  # Every code point to U+3000, every 97th beyond it, and the invisible characters of the higher planes, each alone, at
  # the start, in the middle and at the end of a key; then the shapes a key can have that aren't about one character.
  def corpus
    points = (0..0x3000).to_a + (0x3001..0x10FFFF).step(97).to_a +
             [0x2060, 0x2064, 0x206F, 0xFEFF, 0xFFF9, 0xFFFB, 0xE0001, 0xE007F, 0xE0100]
    characters = points.grep_v(0xD800..0xDFFF).map { |point| [point].pack("U") }
    keys = characters.flat_map { |char| [char, "#{char}x", "x#{char}x", "x#{char}"] }
    keys + ["", " ", "a b", "a/b", "/", "a/", "/a", "a//b", "a" * 255, "a" * 256, "#{'a' * 254}/",
            "Class#method/squish:L2", "Überprüfung", "チケット", "Invalid\xFF",
            "\xDCber".dup.force_encoding("ISO-8859-1"), "ab".encode("UTF-16LE"),
            "\xE2\x80".dup.force_encoding("BINARY"), "a".dup.force_encoding("US-ASCII"), "é".encode("ISO-8859-1")]
  end

  it "declares exactly the keys Coolhand::DeclaredContext.valid_key? accepts" do
    skip "the coolhand gem isn't installed" unless coolhand_installed?
    keys = corpus
    agent = described_class.allocate

    expected = coolhand_verdicts(keys)
    differing = keys.each_index.reject { |index| agent.send(:declarable?, keys[index]) == expected[index] }

    expect(expected).to include(true, false)
    expect(differing.first(10).map { |index| [keys[index], expected[index]] })
      .to be_empty, "#{differing.size} keys differ; [key, Coolhand's verdict] for the first ten"
  end
end
