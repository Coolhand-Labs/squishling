# frozen_string_literal: true

module Squishling
  # A call id the caller supplies (Squishling.with_call_id), in place of the UUID Squishling generates. It names the
  # first squished call started inside the block (whether that call then takes the hardened path or the LLM), so within
  # the block each call id and "<call_id>.<n>" request id stays unique; across blocks that is the caller's job.
  # Fiber-local like the Router's frames.
  module CallId
    KEY = :__squishling_call_id__

    # Leaves room for ".<n>" under Coolhand's 255-character limit on a client id.
    MAX_LENGTH = 250

    # Coolhand's limit on a client id, which a request id ("<call_id>.<n>") has to fit under.
    MAX_REQUEST_ID_LENGTH = 255

    # Control and format characters (zero-width, bidi marks), and line and paragraph separators.
    INVISIBLE = /[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/

    EDGE_SPACE = /\A[[:space:]]|[[:space:]]\z/

    # What Squishling.with_call_id yields: the id the block supplied, and, once the call that claimed it has ended,
    # the id of the request whose output it accepted. Requests are numbered as they start, so after a retry or an
    # escalation that is not always "<call_id>.1". experiment and arm name the experiment that assigned the call
    # ("Class#method/name") and the arm it got (:champion or :challenger), or are nil.
    class Handle
      attr_reader :call_id, :accepted_request_id, :experiment, :arm

      def initialize(call_id)
        @call_id = call_id
        @claimed = false
        @accepted_request_id = nil
        @experiment = nil
        @arm = nil
      end

      # Records the experiment arm the claiming call was assigned. Not public API.
      def assign!(experiment, arm) # :nodoc:
        @experiment = experiment
        @arm = arm
      end

      # Marks the id taken, and returns whether it was free. Not public API.
      def claim! # :nodoc:
        return false if @claimed

        @claimed = true
      end

      # Records the request the claiming call accepted. Not public API.
      def accept!(request_id) # :nodoc:
        @accepted_request_id = request_id
      end

      def inspect
        assigned = experiment ? " experiment=#{experiment.inspect} arm=#{arm.inspect}" : ""
        "#<#{self.class} call_id=#{call_id.inspect} accepted_request_id=#{accepted_request_id.inspect}#{assigned}>"
      end
      alias_method :to_s, :inspect
    end

    # Declared ids remembered per method, to warn once when one repeats.
    REPEAT_MEMORY = 1_000

    LOCK = Mutex.new
    private_constant :LOCK

    module_function

    # Runs the block, yielding a Handle, with id waiting to be claimed by the first squished call it starts. Returns
    # the block's value.
    def with(id, &block)
      handle = Handle.new(validate(id))
      previous = Thread.current[KEY]
      begin
        Thread.current[KEY] = handle
        # A lambda or method that takes no argument (how the block was written before it was yielded a handle) works.
        block.lambda? && block.arity.zero? ? yield : yield(handle)
      ensure
        Thread.current[KEY] = previous
      end
    end

    # The block's Handle the first time it is asked for inside a with block, nil after that and outside one.
    def claim
      handle = Thread.current[KEY]
      handle if handle&.claim!
    end

    # A call_id: declaration (squishling call_id:, squish call_id:): the name of an input (a Symbol), a Proc that gets
    # the inputs as keywords (instance_exec'd on the receiver), false to turn off an inherited one, or nil to leave it
    # unset.
    def normalize_source(source, where)
      return source if source.nil? || source == false || source.is_a?(Symbol) || source.is_a?(Proc)

      raise ConfigurationError, "#{where} call_id: must be the name of an input (a Symbol), a Proc, or false, " \
                                "got #{Appendices.describe(source)}"
    end

    # The id a declaration gives one call: the input's value, or the Proc's, as a String; nil (a generated UUID) when
    # that is nil, or nil when there is no declaration. Raises ConfigurationError when it isn't an acceptable id (see
    # #validate). label names the method.
    def declared(source, receiver, inputs, label)
      return unless source

      value = source.is_a?(Proc) ? receiver.instance_exec(**inputs, &source) : inputs[source]
      return if value.nil?

      id = validate(value.is_a?(Symbol) || value.is_a?(Integer) ? value.to_s : value, "#{label} call_id:")
      warn_if_repeated(label, id)
      id
    end

    # Forgets the declared ids seen so far, and the methods already warned about. For specs; not public API.
    def reset! # :nodoc:
      LOCK.synchronize do
        @seen = {}
        @warned = {}
      end
    end

    # The id as a frozen UTF-8 String. Coolhand drops a client id that is blank, over 255 characters, or has control
    # or invisible characters, so they are refused here, where the mistake can be seen. max is the longest id taken.
    def validate(id, what = "with_call_id", max: MAX_LENGTH)
      text = utf8(id)
      return text.freeze if text && acceptable?(text, max)

      raise ConfigurationError, "#{what} needs a String of 1-#{max} characters with no surrounding " \
                                "whitespace or control or invisible characters, got #{Appendices.describe(id)}"
    end

    # The request id as a frozen UTF-8 String ("<call_id>.<n>", as an apprentice's report names it), under the same
    # rules as a call id except for the room left for the suffix. what names the argument in the error.
    def validate_request_id(id, what)
      validate(id, what, max: MAX_REQUEST_ID_LENGTH)
    end

    # Logs, once per method, that a declared id came up again: its request ids then repeat, which makes feedback sent
    # by client_unique_id ambiguous. Remembers the last REPEAT_MEMORY ids per method until it has warned. The log line
    # names the method, never the id. The memory is per label for the life of the process, so classes created on the
    # fly (each has its own label) leave a bounded set of ids behind.
    def warn_if_repeated(label, id)
      return unless LOCK.synchronize { repeat?(label, id) }

      Squishling.config.logger&.warn(
        "[Squishling] #{label} call_id: gave an id a second time, so its request ids repeat and feedback by " \
        "client_unique_id can't tell the calls apart; declare an id that is unique to each call"
      )
    end
    private_class_method :warn_if_repeated

    def repeat?(label, id)
      @seen ||= {}
      @warned ||= {}
      return false if @warned.key?(label)

      seen = (@seen[label] ||= {})
      if seen.key?(id)
        @seen.delete(label)
        return @warned[label] = true
      end

      seen.shift if seen.size >= REPEAT_MEMORY
      seen[id] = true
      false
    end
    private_class_method :repeat?

    def utf8(id)
      text = id.encode(Encoding::UTF_8) if id.is_a?(String)
      text if text&.valid_encoding? # encoding to the same encoding doesn't check it
    rescue EncodingError
      nil
    end
    private_class_method :utf8

    def acceptable?(text, max = MAX_LENGTH)
      !text.empty? && text.length <= max && !text.match?(EDGE_SPACE) && !text.match?(INVISIBLE)
    end
    private_class_method :acceptable?
  end
end
