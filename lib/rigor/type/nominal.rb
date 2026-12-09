# frozen_string_literal: true

require_relative "../trinary"
require_relative "../value_semantics"
require_relative "acceptance_router"
require_relative "anonymous_class_name"
require_relative "plain_lattice"

module Rigor
  module Type
    # An instance type for a Ruby class or module. The class is identified by its fully-qualified Ruby
    # name; the registry attached to the environment owns the class lookup.
    #
    # Slice 4 phase 2d adds `type_args`: an ordered, frozen array of `Rigor::Type` values that carry the
    # receiver's generic instantiation. The empty array is the canonical "raw" form (`Nominal[Array]`); a
    # non-empty array represents an applied generic (`Nominal[Array, [Integer]]`). Two Nominals are
    # structurally equal only when their `class_name` AND `type_args` match, so the raw form and any
    # applied form are intentionally distinct values. Acceptance routes treat the raw form leniently for
    # backward compatibility with phase 2b call sites that have not yet learned to carry generics.
    #
    # Type arguments MUST be `Rigor::Type` instances. The constructor freezes the array; callers MUST NOT
    # mutate it after construction.
    #
    # See docs/type-specification/rbs-compatible-types.md.
    class Nominal
      attr_reader :class_name, :type_args

      # The shared empty argument list. The raw form `Nominal["Array"]` is by far the most constructed
      # type (~600k on the lib self-check); a fresh `[]` default plus its defensive `dup` cost two
      # allocations per construction for an array nobody can observe.
      EMPTY_TYPE_ARGS = [].freeze

      def initialize(class_name, type_args = EMPTY_TYPE_ARGS)
        raise ArgumentError, "class_name must be a String, got #{class_name.class}" unless class_name.is_a?(String)
        raise ArgumentError, "class_name must not be empty" if class_name.empty?
        raise ArgumentError, "type_args must be an Array, got #{type_args.class}" unless type_args.is_a?(Array)

        @class_name = class_name.freeze
        # A frozen array is already immutable, so sharing it is unobservable; only a mutable one is copied.
        @type_args = type_args.frozen? ? type_args : type_args.dup.freeze
        freeze
      end

      def describe(verbosity = :short)
        rendered_name = AnonymousClassName.display(class_name)
        return rendered_name if type_args.empty?

        rendered = type_args.map { |t| t.describe(verbosity) }.join(", ")
        "#{rendered_name}[#{rendered}]"
      end

      # Classes RBS declares without a type parameter, on which Rigor carries one of its own: the element type of
      # the `Enumerator::ArithmeticSequence` that `Integer#step` returns (issue #1794). RBS has no slot for it, so
      # the argument erases away.
      RIGOR_PRIVATE_TYPE_ARGS = %w[Enumerator::ArithmeticSequence].freeze

      def erase_to_rbs
        return "untyped" if AnonymousClassName.match?(class_name)
        return class_name if type_args.empty? || RIGOR_PRIVATE_TYPE_ARGS.include?(class_name)

        rendered = type_args.map(&:erase_to_rbs).join(", ")
        "#{class_name}[#{rendered}]"
      end

      include Rigor::Type::PlainLattice

      include Rigor::Type::AcceptanceRouter

      include Rigor::ValueSemantics

      value_fields :class_name, :type_args

      # Issue #3847 — {OpenedNominal} is a subclass, so equality is exact-class: a plain and an opened nominal of one
      # class never compare equal, in either order, and their hashes differ already (`ValueSemantics` keys on the
      # class).
      def ==(other)
        other.instance_of?(self.class) && class_name == other.class_name && type_args == other.type_args
      end
      alias eql? ==

      def inspect
        "#<Rigor::Type::Nominal #{describe(:short)}>"
      end
    end
  end
end
