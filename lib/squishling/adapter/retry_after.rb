# frozen_string_literal: true

require "time"

module Squishling
  module Adapter
    # Reads a Retry-After header (RFC 9110): a number of seconds, or an HTTP date, which becomes the seconds from now
    # until it. Anything else (a blank, a negative number, text) is nil, since a provider's header is not ours to trust.
    # A longer wait than MAX is capped to it, so a malformed or hostile value can't park a background job for days.
    module RetryAfter
      MAX = 3600
      SECONDS = /\A\d+(?:\.\d+)?\z/
      private_constant :SECONDS

      module_function

      # value is the header's String (or a number); returns seconds as an Integer or Float, or nil. now is injectable.
      def parse(value, now: Time.now)
        seconds = seconds_of(value.is_a?(Numeric) ? value : value.to_s.scrub("?").strip, now)
        [seconds, MAX].min unless seconds.nil? || seconds.to_f.nan? || seconds.negative?
      end

      def seconds_of(value, now)
        return (value if value.real?) if value.is_a?(Numeric)
        return value.include?(".") ? value.to_f : value.to_i if value.match?(SECONDS)

        [(Time.httpdate(value) - now).ceil, 0].max
      rescue ArgumentError
        nil
      end
      private_class_method :seconds_of
    end
  end
end
