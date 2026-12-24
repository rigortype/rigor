# frozen_string_literal: true

require "prism"

require_relative "../effects/object_effects"
require_relative "../type"
require_relative "acceptance"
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
    # The element becomes `Dynamic[top]`, as the literal seeds' arms make theirs, unless every store is of scalar
    # literals `E` admits. `E` is not kept beside the gradual arm: `String | Dynamic[top]` still fails an `Integer`
    # parameter with the `1` another method pushed. Joining the stored literal's type (`String | Integer`) was tried
    # and reported on correct code, since a value test (`when "end"`, `next if x == -1`, `grep(String)`) does not
    # narrow the joined class away. A `case` over the gradual element has a `nil` arm no clause can rule out, which
    # {UnmatchedCase} keeps from being reported (#4207). An element that lists values keeps its type
    # ({.classes_only?}).
    module ElementStoreFloor
      ObjectEffects = Rigor::Effects::ObjectEffects
      BOOLEAN_CLASSES = %w[TrueClass FalseClass].freeze
      private_constant :ObjectEffects, :BOOLEAN_CLASSES

      # The mutator calls the census saw on one ivar. Enumerates their names, which are all the literal seeds' arms
      # read.
      class Observed
        include Enumerable

        def initialize = @calls = {}

        def record(name, node)
          values = ElementStoreFloor.stored_values(name, node)
          (@calls[name] ||= Set.new) << values&.map { |value| ElementStoreFloor.type_of(value) }
        end

        def each(&) = @calls.each_key(&)

        def empty? = @calls.empty?

        # What each call that can store into a `class_name` stores: a list of types with nil for a value nobody
        # typed, or nil for a call that does not spell its values.
        def stores(class_name)
          @calls.flat_map { |name, stored| ElementStoreFloor.stores?(class_name, name) ? stored.to_a : [] }
        end
      end

      module_function

      # `type` after the `observed` calls. A `non-empty-array[E]` floors its base, and keeps the witness only when no
      # call can empty it. Any other type, a `Hash` included (#4159), is returned as it is.
      def widen(type, observed)
        base = type.is_a?(Type::Difference) ? type.base : type
        return type unless base.is_a?(Type::Nominal) && base.type_args.size == 1

        element = base.type_args.first
        return type unless classes_only?(element)
        return type if observed.stores(base.class_name).all? { |stored| admits?(element, stored) }

        gradual = DynamicOrigin.untyped(DynamicOrigin::WITHHELD_MUTATION_FLOOR)
        floored = Type::Combinator.nominal_of(base.class_name, type_args: [gradual])
        return floored unless type.is_a?(Type::Difference) && observed.all? { |name| keeps_witness?(base, name) }

        Type::Combinator.difference(floored, type.removed)
      end

      # Whether `type` names classes and nothing narrower. An element that lists values (`:add | :sub`) or refines a
      # class keeps its type (#4218): that type can prove `LABELS[op]` or `"ab"[i]` non-nil, and over an untyped key the
      # lookup's `nil` would report on correct code.
      def classes_only?(type)
        case type
        when Type::Nominal then !BOOLEAN_CLASSES.include?(type.class_name) && type.type_args.all? { classes_only?(it) }
        when Type::Union then type.members.all? { classes_only?(it) }
        when Type::Tuple then type.elements.all? { classes_only?(it) }
        when Type::Constant then type.value.nil?
        else type.is_a?(Type::Dynamic)
        end
      end

      def admits?(element, stored)
        !stored.nil? && stored.all? { |type| type && element.accepts(type).yes? }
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

        case kept_arguments(name)
        when ["kept"] then args
        when ["parts_kept"] then args.flat_map(&:elements) if args.all?(Prism::ArrayNode)
        when { "rest" => "kept" } then args.drop(1)
        when { "first" => "kept" } then node.block ? nil : args.first(1)
        end
      end

      # Which arguments of a call named `name` the receiver keeps, and whether it keeps them (`kept`) or their elements
      # (`parts_kept`), from the object-effects table; nil where the row does not say.
      def kept_arguments(name)
        row = ObjectEffects.row("Array", name) || ObjectEffects.row("Set", name)
        row&.facets&.fetch("arguments", nil)
      end

      # `@a[0] = v` and `@a[0] ||= v`. A Range or a start and a length splice an Array's elements in; no literal
      # {.type_of} types is one, so the index does not matter.
      def indexed_value(node)
        case node
        when Prism::CallNode then plain_arguments(node)&.last(1)
        when Prism::IndexOrWriteNode, Prism::IndexAndWriteNode then [node.value]
        end
      end

      # The positional arguments, or nil when a splat or a `...` hides what the call passes.
      def plain_arguments(node)
        args = node.arguments&.arguments || []
        args unless args.any? do |arg|
          arg.is_a?(Prism::SplatNode) || arg.is_a?(Prism::ForwardingArgumentsNode)
        end
      end

      # The type of a scalar literal, or nil for any other node.
      def type_of(node)
        case node
        when Prism::IntegerNode, Prism::FloatNode then Type::Combinator.constant_of(node.value)
        when Prism::SymbolNode then symbol_type(node.unescaped)
        when Prism::StringNode then Type::Combinator.constant_of(node.unescaped)
        when Prism::InterpolatedStringNode then Type::Combinator.nominal_of("String")
        when Prism::InterpolatedSymbolNode then Type::Combinator.nominal_of("Symbol")
        when Prism::TrueNode then Type::Combinator.constant_of(true)
        when Prism::FalseNode then Type::Combinator.constant_of(false)
        when Prism::NilNode then Type::Combinator.constant_of(nil)
        end
      end

      # A name with invalid bytes is a syntax error `rigor check` reports; it has no Symbol to build.
      def symbol_type(name)
        Type::Combinator.constant_of(name.to_sym) if name.valid_encoding?
      end
    end
  end
end
