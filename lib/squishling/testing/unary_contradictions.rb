# frozen_string_literal: true

module Squishling
  module Testing
    # A witness for rejecting a deterministic one-leaf transform from labeled samples.
    module UnaryContradictions
      module_function

      # Rows is an Array of [flat source Hash, expected scalar] pairs, with complete, immutable JSON scalar leaves.
      # Keys in candidates are developer-chosen pointers. Values compare using Ruby's strict eql?.
      # Returns only contradicted candidates, with zero-based row pairs; absence is not proof of correctness.
      def find(rows, candidates:)
        candidates.filter_map do |pointer|
          witness = pair(rows, pointer)
          [pointer, witness] if witness
        end.to_h
      end

      def pair(rows, pointer)
        first = {}
        index = 0
        while index < rows.length
          row = rows[index]
          value = row.first.fetch(pointer)
          prior = first[value]
          return [prior, index] if prior && !rows[prior].last.eql?(row.last)

          first[value] = index unless prior
          index += 1
        end
        nil
      end
      private_class_method :pair
    end
  end
end
