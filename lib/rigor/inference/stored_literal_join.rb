# frozen_string_literal: true

require "prism"

require_relative "../type"
require_relative "content_join"
require_relative "mutation_widening"
require_relative "refinement_mutation"
require_relative "set_mutation"

module Rigor
  module Inference
    # Issue #2426 — what a typed `Array[E]` / `Set[E]` holds once the mutator calls a class makes on it may have run.
    # The class-ivar census asks: `@a = ARGV.dup` in one method, `@a << 1` in another, and `Array[String]` at every
    # other method's entry reported `@a.last.abs` on correct code.
    #
    # A stored scalar literal `E` does not admit joins the element: `Array[Integer | String]`. The element is not
    # floored to `Dynamic[top]`, as the literal seeds' arms floor theirs: no `case` is exhaustive over `Dynamic[top]`,
    # so one that covers every value stored would gain a `nil` arm and report on correct code. For the same reason a
    # store of anything else (`<< x`, `map!`) changes nothing: it says neither that `E` still holds nor what else does.
    # A stored `nil` changes nothing either, since `E | nil` reports at every unguarded read of the element.
    module StoredLiteralJoin
      # The mutator calls the census saw on one ivar. Enumerates their names, which are all the literal seeds' arms
      # read; {#stored} answers the literal types each name stores.
      class Observed
        include Enumerable

        def initialize = @calls = {}

        def record(name, node)
          types = (StoredLiteralJoin.stored_values(name, node) || []).filter_map { |v| StoredLiteralJoin.type_of(v) }
          (@calls[name] ||= Set.new).merge(types)
        end

        def each(&) = @calls.each_key(&)

        def empty? = @calls.empty?

        def stored(class_name)
          @calls.flat_map { |name, types| StoredLiteralJoin.stores?(class_name, name) ? types.to_a : [] }
        end
      end

      # The content adders both classes have, and each class's own.
      ADDERS = {
        "Array" => %i[<< push append unshift prepend insert fill concat replace []=].to_set.freeze,
        "Set" => %i[<< add add? merge replace].to_set.freeze
      }.freeze
      private_constant :ADDERS

      module_function

      # `type` after the `observed` calls. A `non-empty-array[E]` joins into its base, and keeps the witness only when
      # no call can empty it. Any other type, a `Hash` included (#4159), is returned as it is.
      def widen(type, observed)
        base = type.is_a?(Type::Difference) ? type.base : type
        return type unless base.is_a?(Type::Nominal) && base.type_args.size == 1

        element = base.type_args.first
        foreign = observed.stored(base.class_name).reject { |stored| element.accepts(stored).yes? }
        return type if foreign.empty?

        joined = Type::Combinator.union(element, *foreign.map { |stored| member(element, stored) })
        joined = Type::Combinator.nominal_of(base.class_name, type_args: [joined])
        return joined unless type.is_a?(Type::Difference) && observed.all? { |name| keeps_witness?(base, name) }

        Type::Combinator.difference(joined, type.removed)
      end

      def stores?(class_name, name) = ADDERS[class_name]&.include?(name) || false

      # A number or a String joins as its class, unless the element already lists values of that class (`1 | 2`), which
      # clauses may name one by one. A Symbol and a boolean are named one by one, so they keep their value.
      def member(element, stored)
        return stored unless stored.is_a?(Type::Constant)
        return stored if [Symbol, TrueClass, FalseClass].include?(stored.value.class)

        listed = ContentJoin.union_members(element).any? do |m|
          m.is_a?(Type::Constant) && m.value.instance_of?(stored.value.class)
        end
        listed ? stored : Type::Combinator.nominal_of(stored.value.class.name)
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
        when :concat, :merge, :replace then args.grep(Prism::ArrayNode).flat_map(&:elements)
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

      # The arguments, or nil when a splat hides which position each one takes.
      def plain_arguments(node)
        args = node.arguments&.arguments || []
        args unless args.any?(Prism::SplatNode)
      end

      # The type of a non-`nil` scalar literal, or nil for any other node.
      def type_of(node)
        case node
        when Prism::IntegerNode, Prism::FloatNode then Type::Combinator.constant_of(node.value)
        when Prism::SymbolNode then symbol_type(node.unescaped)
        when Prism::StringNode then Type::Combinator.constant_of(node.unescaped)
        when Prism::InterpolatedStringNode then Type::Combinator.nominal_of("String")
        when Prism::InterpolatedSymbolNode then Type::Combinator.nominal_of("Symbol")
        when Prism::TrueNode then Type::Combinator.constant_of(true)
        when Prism::FalseNode then Type::Combinator.constant_of(false)
        end
      end

      # A name with invalid bytes is a syntax error `rigor check` reports; it has no Symbol to build.
      def symbol_type(name)
        name.valid_encoding? ? Type::Combinator.constant_of(name.to_sym) : Type::Combinator.nominal_of("Symbol")
      end
    end
  end
end
