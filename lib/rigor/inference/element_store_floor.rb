# frozen_string_literal: true

require "prism"

require_relative "../type"
require_relative "dynamic_origin"
require_relative "mutation_widening"
require_relative "refinement_mutation"
require_relative "rewrite_mutation"
require_relative "set_mutation"
require_relative "unknown_store_widening"

module Rigor
  module Inference
    # Issue #2426 — what a typed `Array[E]` / `Set[E]` holds once the mutator calls a class makes on it may have run.
    # The class-ivar census asks: `@a = ARGV.dup` in one method, `@a << 1` in another, and `Array[String]` at every
    # other method's entry reported `@a.last.abs` on correct code.
    #
    # The floor replaces `E` with `Dynamic[top]`; `E` is not kept beside it, since `String | Dynamic[top]` still fails
    # an `Integer` parameter with the `1` another method pushed. It has a cost on correct code: no `case` is exhaustive
    # over `Dynamic[top]`, so one without an `else` gains a `nil`. So a store floors `E` only where it is
    #
    # - known to put in a value `E` does not admit (`<< 1` into `Array[String]`); or
    # - unknown (`<< x`, `map!`), and `E` is not a union. A union is what clauses are written to exhaust, and an
    #   unknown store is no evidence that a clause is missing.
    #
    # A call that only removes or reorders is no store.
    module ElementStoreFloor
      # One call that can store: its name and the type of each value it puts in, `nil` for a value nobody typed.
      Store = Data.define(:name, :types)

      # The mutator calls the census saw on one ivar. Enumerates their names, which are all the literal carriers' arms
      # read.
      class Observed
        include Enumerable

        attr_reader :stores

        def initialize
          @names = Set.new
          @stores = Set.new
        end

        # `declared` types an argument node the caller knows more about (a parameter with a declared type).
        def record(name, node, declared = {})
          @names << name
          return unless ElementStoreFloor.stores?("Array", name) || ElementStoreFloor.stores?("Set", name)

          values = ElementStoreFloor.stored_values(name, node)
          types = values ? values.map { |v| declared[v] || ElementStoreFloor.literal_type(v) } : [nil]
          @stores << Store.new(name: name, types: types)
        end

        def each(&) = @names.each(&)

        def empty? = @names.empty?
      end

      module_function

      # `type` after the `observed` calls. A `non-empty-array[E]` floors its base, and keeps the witness only when no
      # call can empty it. Any other type, a `Hash` included (#4159), is returned as it is.
      def widen(type, observed)
        base = type.is_a?(Type::Difference) ? type.base : type
        return type unless base.is_a?(Type::Nominal) && base.type_args.size == 1
        return type unless observed.stores.any? { |store| floors?(base, store) }

        gradual = DynamicOrigin.untyped(DynamicOrigin::WITHHELD_MUTATION_FLOOR)
        floored = Type::Combinator.nominal_of(base.class_name, type_args: [gradual])
        return floored unless type.is_a?(Type::Difference) && observed.all? { |name| keeps_witness?(base, name) }

        Type::Combinator.difference(floored, type.removed)
      end

      def floors?(base, store)
        return false unless stores?(base.class_name, store.name)

        element = base.type_args.first
        store.types.any? do |type|
          verdict = element.accepts(type) unless type.nil? || type.is_a?(Type::Dynamic)
          verdict.nil? || verdict.maybe? ? !element.is_a?(Type::Union) : verdict.no?
        end
      end

      # Whether a call named `name` can put an element into an instance of `class_name` that was not there before.
      def stores?(class_name, name)
        case class_name
        when "Array"
          MutationWidening::ARRAY_MUTATORS.include?(name) && !UnknownStoreWidening::VALUE_PRESERVING.include?(name)
        when "Set" then SetMutation::CONTENT_ADDERS.include?(name) || RewriteMutation::REPLACED["Set"].key?(name)
        else false
        end
      end

      def keeps_witness?(base, name)
        !MutationWidening::ARRAY_MUTATORS.include?(name) ||
          RefinementMutation.preserves_witness?(base.class_name, name)
      end

      # The nodes of the values the call `node` named `name` puts in, or nil where they are not written at the call.
      def stored_values(name, node)
        return indexed_value(node) if name == :[]=
        return nil unless node.is_a?(Prism::CallNode)

        args = plain_arguments(node)
        return nil if args.nil?

        case name
        when :<<, :push, :append, :unshift, :prepend, :add, :add? then args
        when :insert then args.drop(1)
        when :fill then node.block ? nil : args.first(1)
        when :concat, :merge, :replace then literal_elements(args)
        end
      end

      # `@a[0] = v` and `@a[0] ||= v`. An index that is no Integer literal may be a Range, which splices `v`'s elements.
      def indexed_value(node)
        case node
        when Prism::CallNode
          args = plain_arguments(node)
          [args.last] if args&.size == 2 && args.first.is_a?(Prism::IntegerNode)
        when Prism::IndexOrWriteNode, Prism::IndexAndWriteNode
          args = plain_arguments(node)
          [node.value] if args&.size == 1 && args.first.is_a?(Prism::IntegerNode)
        end
      end

      # The positional arguments, or nil when a splat, a `...` or a keyword hides what the call passes.
      def plain_arguments(node)
        args = node.arguments&.arguments || []
        args unless args.any? do |arg|
          arg.is_a?(Prism::SplatNode) || arg.is_a?(Prism::KeywordHashNode) || arg.is_a?(Prism::ForwardingArgumentsNode)
        end
      end

      def literal_elements(args)
        return nil unless args.all? { |arg| arg.is_a?(Prism::ArrayNode) && arg.elements.none?(Prism::SplatNode) }

        args.flat_map(&:elements)
      end

      # The type of a scalar literal, or nil for any other node.
      def literal_type(node)
        case node
        when Prism::IntegerNode, Prism::FloatNode then Type::Combinator.constant_of(node.value)
        when Prism::SymbolNode then Type::Combinator.constant_of(node.unescaped.to_sym)
        when Prism::StringNode then Type::Combinator.constant_of(node.unescaped)
        when Prism::InterpolatedStringNode then Type::Combinator.nominal_of("String")
        when Prism::InterpolatedSymbolNode then Type::Combinator.nominal_of("Symbol")
        when Prism::TrueNode then Type::Combinator.constant_of(true)
        when Prism::FalseNode then Type::Combinator.constant_of(false)
        when Prism::NilNode then Type::Combinator.constant_of(nil)
        end
      end
    end
  end
end
