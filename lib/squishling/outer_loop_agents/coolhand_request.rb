# frozen_string_literal: true

module Squishling
  module OuterLoopAgents
    class Coolhand
      # One request made inside Coolhand.with_context, at most once and at least once, whatever the coolhand gem does
      # around it: a block it runs twice returns the first run's result, and one it never runs is run afterwards,
      # undeclared. The request's own error is kept, so an error the gem raises while it unwinds can't replace it.
      class DeclaredRequest
        def initialize(request)
          @request = request
          @state = :pending
        end

        # Whether Coolhand never ran the block.
        def pending? = @state == :pending

        # The request, the first time the block runs.
        def call
          return @result unless pending?

          @state = :running
          @result = @request.call
          @state = :done
          @result
        rescue Exception => e # rubocop:disable Lint/RescueException -- kept, so the gem can't replace it, and re-raised
          @error = e
          raise
        end

        # After with_context returned: the request's own error (when the gem swallowed it), the result, or the request,
        # made now, if Coolhand never ran it.
        def finish
          raise @error if @error

          pending? ? call : @result
        end

        # After with_context raised: the request's own error again, else (having told the block what the gem raised)
        # the result, or the request made now if Coolhand never ran it.
        def recover(error)
          yield error unless @error
          finish
        end
      end
    end
  end
end
