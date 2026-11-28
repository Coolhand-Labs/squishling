# frozen_string_literal: true

require "logger"
require "open3"
require "rbconfig"
require "tmpdir"

RSpec.describe Squishling::Apprentice::ThreadRunner do
  let(:io) { StringIO.new }
  let(:gate) { Queue.new }

  before { Squishling.configure { |c| c.logger = Logger.new(io) } }

  after { gate.close }

  it "runs jobs off the caller's thread, and drains" do
    runner = described_class.new
    threads = Queue.new

    expect(runner.call(-> { threads << Thread.current })).to be(true)
    expect(runner.drain(timeout: 5)).to be(true)

    thread = threads.pop
    expect(thread).not_to equal(Thread.current)
    expect(thread.name).to eq("squishling-apprentice")
    expect(runner.pending).to eq(0)
  end

  it "refuses a name that isn't a non-empty String, at construction" do
    [nil, "", "  ", :coolhand].each do |name|
      expect { described_class.new(name:) }
        .to raise_error(Squishling::ConfigurationError, /name: must be a non-empty String/)
    end
  end

  it "names its runs in its log lines, and its threads, after name:" do
    runner = described_class.new(size: 1, max_queue: 1, name: "Coolhand feedback")
    blocked = gate

    expect(runner.call(-> { blocked.pop })).to be(true)
    expect(runner.call(-> {})).to be(false)

    expect(io.string).to include("Coolhand feedback run dropped: 1 runs already pending")
    expect(Thread.list.map(&:name)).to include("squishling-coolhand-feedback")
    gate << :go
    expect(runner.drain(timeout: 5)).to be(true)
  end

  it "drops a job beyond max_queue pending runs, and logs it" do
    runner = described_class.new(size: 1, max_queue: 1)
    blocked = gate

    expect(runner.call(-> { blocked.pop })).to be(true)
    expect(runner.call(-> {})).to be(false)

    expect(runner.pending).to eq(1)
    expect(io.string).to include("apprentice run dropped: 1 runs already pending")
    expect(runner.drain(timeout: 0.05)).to be(false)
    gate << :go
    expect(runner.drain(timeout: 5)).to be(true)
  end

  it "keeps working after a job raises, and logs it" do
    runner = described_class.new(size: 1)
    ran = Queue.new

    runner.call(-> { raise IOError, "stats down" })
    runner.call(-> { ran << :second })
    runner.drain(timeout: 5)

    expect(ran.pop).to eq(:second)
    expect(io.string).to include("apprentice run failed: IOError")
    expect(io.string).not_to include("stats down")
  end

  it "counts a job that raises a non-StandardError as finished" do
    runner = described_class.new(size: 1)

    runner.call(-> { raise NotImplementedError, "todo" })

    expect(runner.drain(timeout: 5)).to be(true)
    expect(runner.pending).to eq(0)
    expect(io.string).to include("apprentice run failed: NotImplementedError")
  end

  it "doesn't count a run whose thread couldn't start" do
    runner = described_class.new(size: 1)
    allow(Thread).to receive(:new).and_raise(ThreadError, "can't create Thread")

    expect { runner.call(-> {}) }.to raise_error(ThreadError)
    expect(runner.pending).to eq(0)
  end

  it "starts afresh in a forked child, which inherits no threads" do
    runner = described_class.new(size: 1, max_queue: 1)
    blocked = gate
    runner.call(-> { blocked.pop })
    allow(Process).to receive(:pid).and_return(Process.pid + 1)

    expect(runner.pending).to eq(0)
    expect(runner.drain(timeout: 0)).to be(true)
    ran = Queue.new
    expect(runner.call(-> { ran << :child })).to be(true)
    expect(ran.pop).to eq(:child)
  end

  it "wraps each job in the Rails executor when there is one" do
    wrapped = Queue.new
    executor = Object.new.tap do |object|
      object.define_singleton_method(:wrap) do |&block|
        wrapped << :wrapped
        block.call
      end
    end
    application = Struct.new(:executor).new(executor)
    stub_const("Rails", Module.new { define_singleton_method(:application) { application } })
    runner = described_class.new

    ran = Queue.new
    runner.call(-> { ran << :job })
    runner.drain(timeout: 5)

    expect([wrapped.pop, ran.pop]).to eq(%i[wrapped job])
  end

  it "takes a positive size and max_queue" do
    expect { described_class.new(size: 0) }
      .to raise_error(Squishling::ConfigurationError, /size: must be a positive Integer, got 0/)
    expect { described_class.new(max_queue: "10") }
      .to raise_error(Squishling::ConfigurationError, /max_queue: must be a positive Integer/)
  end

  it "can be configured as the runner itself" do
    runner = described_class.new(size: 1)
    Squishling.configure { |c| c.apprentice_runner = runner }

    expect(Squishling::Apprentice.runner).to equal(runner)
    expect(Squishling::Apprentice.drain(timeout: 1)).to be(true)
  end

  # at_exit hooks run in the reverse order the runners registered them, so the feedback worker's hook can run before
  # the last shadow run (which queues feedback as it finishes) is done. A process is the only way to see it.
  it "sends the Coolhand feedback of a shadow run that finishes during the exit drain" do
    Dir.mktmpdir do |dir|
      sent = File.join(dir, "sent.txt")
      script = <<~RUBY
        require "squishling"
        module Coolhand
          def self.with_context(client_unique_id: nil, **) = yield
          def self.configuration = Struct.new(:api_key, :enabled).new("k", true)
          def self.feedback_service
            Object.new.tap do |service|
              service.define_singleton_method(:create_feedback) do |feedback|
                sleep 0.2
                File.write(ARGV[0], "SENT \#{feedback[:client_unique_id]}\n", mode: "a")
              end
            end
          end
        end
        class Slow < Squishling::Adapter::Base
          def initialize = (super; @calls = 0)
          def complete(_request)
            @calls += 1
            sleep 0.4 if @calls > 1
            Squishling::Adapter::Response.new(content: { "tags" => 5 })
          end
        end
        klass = Class.new do
          include Squishling
          squishling model: "m", purpose: "x", apprentice_mode: true
          output_schema { array :tags, of: :string }
          def call = { tags: ["a"] }
          def self.name = "Triage"
        end
        Squishling.configure { |c| c.apprentice_runner = :thread; c.adapter = Slow.new }
        klass.call
        Squishling::Apprentice.drain(timeout: 5)                # the first run registers the exit hooks, apprentice first
        Squishling::OuterLoopAgents::Coolhand.drain(timeout: 5) # and the feedback worker's after it
        klass.call                                              # still running when the process exits
      RUBY
      lib = File.expand_path("../../../lib", __dir__)
      out, status = Open3.capture2e(RbConfig.ruby, "-I", lib, "-e", script, sent)

      expect(status.success?).to be(true), out
      expect(File.exist?(sent) ? File.readlines(sent).size : 0).to eq(2), out
    end
  end
end
