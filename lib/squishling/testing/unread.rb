# frozen_string_literal: true

module Squishling
  module Testing
    # Does a hardened Ruby path answer inputs holding text it never read? Agreement with the LLM on recorded calls
    # can't tell: a path that picks out the fields it needs and skips the rest agrees on every ordinary input, and a
    # rare change (a rebate line, a correction) sits in what it skips. For every call the Ruby path answers, this adds
    # a line after each line and a sentence at each line's end and between its sentences (where a capital letter
    # follows), one at a time, to one String input, and runs the copy with provider calls forbidden. No model is
    # involved, and each run gets its own copy of the inputs (see PlainCopy).
    #
    # It is a floor, not a proof: the added text is a few fixed sentences unless you give your own.
    module Unread
      LINES = ["Note: see the correction sent separately.", "Refunded: this was refunded in full."].freeze
      SENTENCES = ["A correction was sent separately.", "This was since refunded in full."].freeze
      SENTENCE_END = /(?<=[.;!?])\s+(?=\p{Lu})/
      private_constant :LINES, :SENTENCES, :SENTENCE_END

      # served: copies the Ruby path still answered. refused: copies that went to the LLM. raised: copies that raised
      # to the caller without trying the LLM. examples: up to three of the served copies' text.
      Report = Struct.new(:served, :refused, :raised, :examples) do
        def tried = served + refused + raised

        def to_s
          "Ruby still answered #{served} of #{tried} copies with text it had never seen (#{raised} raised)"
        end
      end

      module_function

      # calls: an Array of keyword Hashes, as the method is called. field: the String input to add text to. receiver:
      # an instance, for a class whose constructor takes arguments.
      def check(klass, calls, field:, method: :call, receiver: nil, lines: LINES, sentences: SENTENCES)
        validate(calls, field, [*lines, *sentences])
        klass.squishling_definition(method) # raises for a method that isn't squished
        run = ->(inputs) { (receiver || klass.new).public_send(method, **PlainCopy.of(inputs, "unread")) }
        champion_only do
          report_on(run, field, changed_calls(answered(run, calls), field, [*lines], [*sentences]))
        end
      end

      # A failure message when the Ruby path answered a copy, or nil (see Checks).
      def failure(...)
        report = check(...)
        return nil if report.served.zero?

        "expected the Ruby path not to answer text it had never seen, but #{report}, such as:\n#{report.examples.first}"
      end

      def validate(calls, field, additions)
        raise SetupError, "give at least one line or sentence to add" if additions.empty?
        raise SetupError, "calls must be a non-empty Array of keyword Hashes" unless calls.is_a?(Array) && calls.any?
        return if calls.all? { |inputs| inputs.is_a?(Hash) && readable?(inputs[field]) }

        raise SetupError, "every call needs a non-blank UTF-8 String #{field.inspect}"
      end

      def readable?(text)
        text.is_a?(String) && text.valid_encoding? && (text.encoding == Encoding::UTF_8 || text.ascii_only?) &&
          text.match?(/\S/)
      end

      # Runs the block with apprentice mode and experiments off, so only the method as declared runs and no made-up
      # call is reported to an outer-loop agent as a shadow run or an exposure.
      def champion_only(&)
        config = Squishling.config
        previous = config.experiments_enabled
        config.experiments_enabled = false
        Testing.without_apprentice(&)
      ensure
        config.experiments_enabled = previous
      end

      # The calls the Ruby path answers as recorded.
      def answered(run, calls)
        served = calls.select { |inputs| outcome(run, inputs) == :served }
        raise SetupError, "the Ruby path answers none of the #{calls.size} calls" if served.empty?

        served
      end

      def changed_calls(calls, field, lines, sentences)
        calls.flat_map do |inputs|
          copies(inputs.fetch(field), lines, sentences).map { |copy| inputs.merge(field => copy) }
        end
      end

      def report_on(run, field, changed)
        changed.each_with_object(Report.new(0, 0, 0, [])) do |inputs, report|
          result = outcome(run, inputs) { :raised }
          report[result] += 1
          report.examples << inputs[field] if result == :served && report.examples.size < 3
        end
      end

      # :refused when the call tried to reach the provider, whatever it raised then; :served when it finished without.
      # Any other exception propagates, or gives the block's value when there is one.
      def outcome(run, inputs)
        error = nil
        attempts = Testing.no_llm_call do
          run.call(inputs)
        rescue StandardError, NotImplementedError => e
          error = e
        end
        return :refused if attempts.any?
        return :served unless error

        block_given? ? yield : raise(error)
      end

      # The text with one addition at a time. Each line keeps its own line ending (LF or CRLF).
      def copies(text, lines, sentences)
        rows = text.split(/(\r?\n)/, -1).each_slice(2).to_a
        newline = text[/\r?\n/] || "\n"
        places = rows.each_index.to_a
        added_lines = places.product(lines).map do |at, line|
          replace(rows, at, "#{rows[at][0]}#{rows[at][1] || newline}#{line}")
        end
        added_sentences = places.flat_map do |at|
          with_sentence(rows[at][0], sentences).map { |row| replace(rows, at, row) }
        end
        added_lines + added_sentences
      end

      def replace(rows, at, row)
        [*rows[0...at], [row, rows[at][1]], *rows[(at + 1)..]].join
      end

      # The row with each sentence added at its end and between its sentences.
      def with_sentence(row, sentences)
        return [] if row.strip.empty?

        ends = row.enum_for(:scan, SENTENCE_END).map { Regexp.last_match.begin(0) } << row.size
        ends.product(sentences).map { |at, sentence| "#{row[0...at]} #{sentence}#{row[at..]}" }
      end

      private_class_method :validate, :readable?, :champion_only, :answered, :changed_calls, :report_on, :outcome,
        :copies, :replace, :with_sentence
    end
  end
end
