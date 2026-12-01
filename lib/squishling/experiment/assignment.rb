# frozen_string_literal: true

module Squishling
  class Experiment
    # Which arm a unit gets: its bucket is a hash of the experiment's key and the unit's value into BUCKETS, and the
    # challenger takes the buckets below traffic_percent. No randomness and no stored state, so every process, retry,
    # and deploy agrees, and raising traffic_percent only moves units from the champion to the challenger.
    module Assignment
      BUCKETS = 10_000

      module_function

      def bucket(key, unit)
        Digest::SHA256.digest("#{key}\n#{unit}").unpack1("N") % BUCKETS
      end

      def arm(bucket, traffic_percent)
        bucket < threshold(traffic_percent) ? :challenger : :champion
      end

      # The first bucket the champion keeps.
      def threshold(traffic_percent) = (traffic_percent * 100).round
    end
  end
end
