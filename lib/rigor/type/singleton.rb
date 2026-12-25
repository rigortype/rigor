# frozen_string_literal: true

require_relative "../trinary"
require_relative "../value_semantics"
require_relative "acceptance_router"
require_relative "anonymous_class_name"
require_relative "plain_lattice"

module Rigor
  module Type
    # The type of a Ruby class or module object, RBS's `singleton(Foo)`. It is an upper bound: its inhabitants
    # are the class object `Foo` and the class object of every class below it, not `Foo` alone and not its
    # instances. No carrier says "exactly `Foo`"; the one exact class object the engine reads is a constant
    # reference, known from syntax (`Narrowing::ClassObjectGuardSite`).
    #
    # `Singleton[Foo]` and `Nominal[Foo]` share the same `class_name` but are NEVER equal; they describe
    # disjoint values (class objects vs. instances of the class).
    #
    # See docs/type-specification/rbs-compatible-types.md (`singleton(C)`).
    class Singleton
      attr_reader :class_name

      def initialize(class_name)
        raise ArgumentError, "class_name must be a String, got #{class_name.class}" unless class_name.is_a?(String)
        raise ArgumentError, "class_name must not be empty" if class_name.empty?

        @class_name = class_name.freeze
        freeze
      end

      def describe(_verbosity = :short)
        "singleton(#{AnonymousClassName.display(class_name)})"
      end

      def erase_to_rbs
        return "untyped" if AnonymousClassName.match?(class_name)

        "singleton(#{class_name})"
      end

      include Rigor::Type::PlainLattice

      include Rigor::Type::AcceptanceRouter

      include Rigor::ValueSemantics

      value_fields :class_name

      def inspect
        "#<Rigor::Type::Singleton #{class_name}>"
      end
    end
  end
end
