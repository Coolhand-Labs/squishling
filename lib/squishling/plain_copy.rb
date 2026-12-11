# frozen_string_literal: true

module Squishling
  # A copy of a call's input that the caller's own objects can't be reached through: its Hashes, Arrays, Sets, and
  # Strings copied all the way down (a cycle stays a cycle, and an object reached twice is one copy). What isn't plain
  # data (a model, a Struct, an Image, an IO) can't be copied without running its code, and is shared: an Image is
  # immutable, and the others are the caller's own objects. Used wherever user code gets a call's inputs to hold or
  # change (an apprentice's snapshot, an experiment's arguments: transforms). Internal: not part of the public API.
  module PlainCopy
    module_function

    # value, copied. An input nested past JSON's own limit is refused (as the input pipeline would, with label naming
    # the call), not left to overflow the stack.
    def of(value, label)
      copy(value, {}.compare_by_identity, 0, label)
    end

    def copy(value, seen, depth, label)
      return seen[value] if seen.key?(value)

      raise InputRejectedError.single(Payload::TOO_DEEP, label:) if depth > Payload::Normalizer::MAX_DEPTH

      case value
      when Hash then copy_hash(value, seen, depth, label)
      when Array, Set then copy_collection(value, seen, depth, label)
      when String then value.frozen? ? value : value.dup
      else value
      end
    end

    # Each container is recorded before its contents are copied, so one that holds itself reaches its own copy.
    def copy_hash(hash, seen, depth, label)
      copied = seen[hash] = hash.dup.clear
      hash.each { |key, item| copied[key] = copy(item, seen, depth + 1, label) }
      copied
    end

    def copy_collection(collection, seen, depth, label)
      copied = seen[collection] = collection.dup.clear
      collection.each { |item| copied << copy(item, seen, depth + 1, label) }
      copied
    end

    private_class_method :copy, :copy_hash, :copy_collection
  end
end
