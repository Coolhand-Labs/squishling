# frozen_string_literal: true

require "weakref"

module Squishling
  class Schema
    # A weak reference to a schema class that extends FieldValidation (an instance's class counts), so a Schema, which a
    # cache holds weakly by that class, never keeps a reloaded class alive. A collected class reads as no rules.
    class WeakSource
      # The source of klass (a Class), or nil when it doesn't extend FieldValidation.
      def self.of(klass) = (new(klass) if klass.respond_to?(:squishling_field_validators))

      # The rules of a source, or {} when it is nil (no FieldValidation) or its class was collected.
      def self.validators(source) = source ? source.validators : {}

      def initialize(klass)
        @ref = WeakRef.new(klass)
      end

      # Dereferenced inside the rescue rather than asked `weakref_alive?` first: the class can be collected between
      # that check and the call, and a collected class must read as no rules, never raise.
      def validators
        @ref.squishling_field_validators
      rescue WeakRef::RefError
        {}
      end
    end
    private_constant :WeakSource
  end
end
