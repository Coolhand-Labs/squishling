# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require_relative "../support/dynamic_evaluation"

# Squishling's central LangSec guarantee is that model and provider output is recognized as data and never executed.
# This enforces it structurally: no call in lib/ turns text into code, a constant, or an object, except the few
# below, none of which reads model text.
RSpec.describe DynamicEvaluation do
  # Each entry is a file and how many times it may make each call. The counts are exact: a new call in the file
  # fails, and so does an entry whose call is gone.
  let(:allowed) do
    {
      # The block of `squish_experiment` (and of its `output_schema_override`) is the developer's own DSL, written in
      # the class body; instance_eval only gives it the builder as self. The block is code the developer wrote, never
      # a reply's text.
      "lib/squishling/experiment.rb" => { "instance_eval" => 2 },
      # The block is the developer's own `output_schema` declaration, run against the schema class Squishling just
      # built, to give its field DSL `validate:`. It is never model text.
      "lib/squishling/field_validation.rb" => { "class_eval" => 1 },
      # Walks the name of a class the developer included Squishling in (recorded by ClassRegistry from the class
      # itself) one constant at a time, never autoloading, and only for a segment that matches a constant's name.
      # The name comes from Ruby's own class table, not from a reply or the environment.
      "lib/squishling/class_registry.rb" => { "const_get" => 1 },
      # Reads Squishling's own private constant, `Run::Messages`, by a literal symbol in the source.
      "lib/squishling/testing/request.rb" => { "const_get" => 1 },
    }
  end

  it "finds no call in lib/ that evaluates text, beyond the allow-list" do
    found = described_class.scan_files(File.expand_path("../..", __dir__), ["lib"])
    unexpected, stale = described_class.audit(found, allowed)

    expect(unexpected).to be_empty, "#{described_class::RULE}\nFound:\n  #{unexpected.join("\n  ")}"
    expect(stale).to be_empty, "`allowed` in #{__FILE__} is out of date:\n  #{stale.join("\n  ")}"
  end

  describe ".scan" do
    def names(source) = described_class.scan(source).map(&:name)

    it "finds each call the rule names, however it is spelled" do
      source = <<~RUBY
        eval "a"
        eval("b")
        Kernel.eval("c")
        obj.instance_eval { 1 }
        obj&.class_eval(&block)
        Mod.module_eval "d"
        "Foo".constantize
        name.safe_constantize
        Object.const_get(name)
        ::Object.const_get(:Foo)
        Marshal.load(data)
        ::Marshal.restore(data)
        YAML.load(text)
        Psych.unsafe_load(text)
        Foo::YAML.load_file(path)
        obj.send(:instance_eval, code)
        obj.send(:"class_eval", code)
        obj.eval do
        end
        obj::module_eval(code)
        list.each(&:eval)
        binding.eval(code)
        JSON.load(text)
        "\#{eval(code)}"
      RUBY

      expect(names(source)).to eq(%w[eval eval eval instance_eval class_eval module_eval constantize safe_constantize
                                     const_get const_get load restore load unsafe_load load_file instance_eval
                                     class_eval eval module_eval eval eval load eval])
    end

    it "reports the line of the call" do
      expect(described_class.scan("x = 1\n\nobj.instance_eval { }\n").map(&:line)).to eq([3])
    end

    it "ignores comments, strings, and heredocs that mention the calls" do
      source = <<~RUBY
        # instance_eval, Marshal.load(x), YAML.load(y)
        message = "never eval this; Marshal.load(x)"
        doc = <<~TEXT
          obj.class_eval { }
        TEXT
        =begin
        eval "x"
        =end
      RUBY

      expect(names(source)).to be_empty
    end

    it "ignores the safe spellings and methods that only share a name" do
      source = <<~RUBY
        YAML.safe_load(text)
        Psych.safe_load_file(path)
        JSON.parse(text)
        Marshal.dump(data)
        cache.load(key)
        def eval(input) = input
        def self.const_get(name) = name
        obj.evaluate(code)
      RUBY

      expect(names(source)).to be_empty
    end

    it "ignores a keyword or hash key named like a call" do
      expect(names("configure(eval: 1)\nsettings = { const_get: 2 }\n")).to be_empty
    end

    it "refuses source it can't parse, rather than reading nothing" do
      expect { described_class.scan("def (") }.to raise_error(described_class::ParseError, /does not parse/)
    end
  end

  describe ".scan_files" do
    it "reads .rb and .rake files under the directories, by relative path, leaving out files with no calls" do
      Dir.mktmpdir do |root|
        FileUtils.mkdir_p(File.join(root, "lib", "nested"))
        File.write(File.join(root, "lib", "nested", "a.rb"), "x.instance_eval { }\n")
        File.write(File.join(root, "lib", "b.rake"), "# ünïcode\nMarshal.load(y)\n")
        File.write(File.join(root, "lib", "clean.rb"), "1 + 1\n")
        File.write(File.join(root, "other.rb"), "eval 'x'\n")

        found = described_class.scan_files(root, ["lib"])

        expect(found.transform_values { |calls| calls.map(&:name) })
          .to eq("lib/b.rake" => ["load"], "lib/nested/a.rb" => ["instance_eval"])
      end
    end

    it "names the file it can't parse" do
      Dir.mktmpdir do |root|
        File.write(File.join(root, "bad.rb"), "def (")

        expect do
          described_class.scan_files(root, ["."])
        end.to raise_error(described_class::ParseError, %r{\A./bad\.rb: })
      end
    end
  end

  describe ".audit" do
    let(:calls) { { "lib/a.rb" => described_class.scan("x.instance_eval { }\ny.instance_eval { }\n") } }

    it "excuses exactly the calls the allow-list names" do
      expect(described_class.audit(calls, { "lib/a.rb" => { "instance_eval" => 2 } })).to eq([[], []])
    end

    it "reports a call in a file the allow-list doesn't name, and a file with more than it allows" do
      expect(described_class.audit(calls, {}).first).to eq(["lib/a.rb:1: instance_eval", "lib/a.rb:2: instance_eval"])
      expect(described_class.audit(calls, { "lib/a.rb" => { "instance_eval" => 1 } }).first)
        .to eq(["lib/a.rb:1: instance_eval", "lib/a.rb:2: instance_eval"])
    end

    it "reports an allowed entry with no call left, or fewer than it allows" do
      expect(described_class.audit(calls, { "lib/a.rb" => { "instance_eval" => 3 } }).last)
        .to eq(["lib/a.rb: allows 3 instance_eval, has 2"])
      both = { "lib/a.rb" => { "instance_eval" => 2 }, "lib/b.rb" => { "eval" => 1 } }
      expect(described_class.audit(calls, both).last)
        .to eq(["lib/b.rb: allows 1 eval, has 0"])
    end
  end
end
