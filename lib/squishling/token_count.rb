# frozen_string_literal: true

module Squishling
  # The tokens of every response one call received, by kind, as an exposure reports them ({ input:, output:,
  # cache_read:, cache_write: }). Samples' responses arrive from worker threads, so the totals are taken under a lock;
  # a count the provider didn't report adds nothing.
  class TokenCount
    KINDS = { input: :input_tokens, output: :output_tokens, cache_read: :cache_read_tokens,
              cache_write: :cache_write_tokens }.freeze

    def initialize
      @counts = KINDS.transform_values { 0 }
      @lock = Mutex.new
    end

    # Counts a response's tokens (an Adapter::Response or a judgment, see OuterLoopAgent.usage). Returns the response.
    def add(response)
      usage = OuterLoopAgent.usage(response)
      @lock.synchronize do
        KINDS.each do |kind, reader|
          count = usage.public_send(reader)
          @counts[kind] += count if count.is_a?(Integer) && count.positive?
        end
      end
      response
    end

    def to_h = @lock.synchronize { @counts.dup.freeze }
  end
end
