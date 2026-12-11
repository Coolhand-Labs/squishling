# frozen_string_literal: true

module Squishling
  # Turns a call's arguments and context into the plain JSON the model is sent, in three steps: normalize (files are
  # read, and a Struct, Set, or Exception becomes plain data), sanitize (the developer's hooks, see Sanitizer), and
  # serialize (each file becomes a placeholder, and what no adapter can send is refused). Internal: not part of the
  # public API.
  module Payload
    SENDABLE = (Image::MEDIA_TYPES.keys + Document::MEDIA_TYPES.keys).freeze
    # A Hash key shaped like an identifier, which an error's path may quote as it is (see .join for which keys).
    SAFE_KEY = /\A[A-Za-z_][A-Za-z0-9_-]{0,63}\z/

    # A Hash key that began as a Symbol. Hash keys are Strings once normalized (JSON keys are), so this String marks the
    # ones the developer named in code, which an error's path may quote (see .join). It is equal to the String of the
    # same text, so a Hash behaves as it would with a plain String key. (A sanitizer sees these keys as this String
    # subclass; what is sent is plain JSON.)
    class ChosenKey < String; end

    module_function

    # The JSON body for tree (the call's { arguments:, context: }) and the files it sends, in order: each goes into
    # the JSON as {attached_image: N} or {attached_document: N} (its 1-based number among files of its kind), and the
    # same file passed twice (by content) is attached once. sanitizers run on the receiver, in order. label names the
    # call in an error. Raises InputRejectedError for everything found wrong, before any request.
    def build(tree, label, sanitizers: [], receiver: nil)
      normalizer = Normalizer.new(label)
      node = normalizer.call(tree)
      node = Sanitizer.new(sanitizers, receiver, label, normalizer).call(node) if sanitizers.any?
      files = []
      [json(serialize(node, label, files), label), files]
    end

    # The JSON for one value, with no sanitizing. files collects the files found (see #build). read_files: false opens
    # none (see Normalizer#initialize), for a value that must be plain data.
    def jsonify(value, label, files = [], read_files: true)
      json(serialize(Normalizer.new(label, read_files:).call(value), label, files), label)
    end

    # Plain JSON data for what serialize returned. A value JSON can't carry (an invalid byte, NaN) is refused without
    # the system's message, which quotes it.
    def json(body, label)
      Schema.jsonify(body)
    rescue JSON::JSONError => e
      raise InputRejectedError.single(unrepresentable(e), label:), cause: nil
    end

    TOO_DEEP = "an input is nested too deeply to send as JSON"

    # Why a value can't be JSON, without the value (or the system's message, which quotes it).
    def unrepresentable(error)
      return TOO_DEEP if error.is_a?(JSON::NestingError)

      "an input holds a value JSON can't represent (such as invalid UTF-8 or NaN)"
    end

    def serialize(node, label, files)
      problems = []
      body = serialized(node, files, problems, nil)
      problems.concat(count_problems(files))
      raise InputRejectedError.new(problems, label:) if problems.any?

      body
    end

    # The files the call sends (each once) against max_files and max_total_file_bytes.
    def count_problems(files)
      messages = []
      max = Squishling.config.max_files
      messages << "#{files.size} files is over max_files (#{max})" if max && files.size > max
      total = Squishling.config.max_total_file_bytes
      bytes = files.sum { |file| file.bytesize.to_i }
      messages << Attachment.total_message("the call's files total #{bytes} bytes, which is") if total && bytes > total
      messages.map { |message| InputRejectedError::Rejection.new(nil, message) }
    end

    def serialized(node, files, problems, path)
      case node
      when Image, Document then { placeholder(node) => attach(node, files, problems, path) }
      when Hash then node.to_h { |key, item| [key, serialized(item, files, problems, join(path, key))] }
      when Array then node.each_with_index.map { |item, index| serialized(item, files, problems, "#{path}[#{index}]") }
      else node
      end
    end

    def placeholder(file)
      file.is_a?(Image) ? :attached_image : :attached_document
    end

    # The file's number among the files of its kind (1-based), added to files the first time it is seen. A file no
    # adapter can send, or one over max_file_bytes, is recorded in problems.
    def attach(file, files, problems, path)
      problems.concat(file_problems(file, path))
      kind = files.select { |attached| attached.instance_of?(file.class) }
      existing = kind.index { |attached| attached.equal?(file) || attached == file }
      return existing + 1 if existing

      files << file
      kind.size + 1
    end

    def file_problems(file, path)
      [unsendable(file), too_large(file)].compact.map { |message| InputRejectedError::Rejection.new(path, message) }
    end

    def unsendable(file)
      return unless file.is_a?(Document) && !Document::MEDIA_TYPES.key?(file.media_type)

      type = Attachment.known_type?(file.media_type) ? file.media_type : "an unrecognized file type"
      "#{type} can't be sent to a model (Squishling sends #{SENDABLE.join(', ')}); convert it with squish_sanitize"
    end

    def too_large(file)
      max = Squishling.config.max_file_bytes
      "#{file.bytesize} bytes is over max_file_bytes (#{max})" if max && file.bytesize && file.bytesize > max
    end

    # The String a Hash key becomes once normalized: a Symbol's name stays marked as a ChosenKey, anything else is
    # its to_s, unmarked.
    def key_name(key)
      return key if key.is_a?(ChosenKey)

      key.is_a?(Symbol) ? ChosenKey.new(key.name).freeze : key.to_s
    end

    # path extended by a Hash key, for an error message. Only a Symbol key (or a ChosenKey: one that began as a Symbol)
    # shaped like an identifier is quoted. Every other key is masked as [key], since a Hash keyed by data (an MRN, a
    # name, even a plain "jane_doe") would put that data in the message, and error trackers collect messages.
    def join(path, key)
      quotable = (key.is_a?(Symbol) || key.is_a?(ChosenKey)) && SAFE_KEY.match?(key)
      return path ? "#{path}.#{key}" : key.to_s if quotable

      "#{path}[key]"
    end
  end
end
