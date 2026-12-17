# frozen_string_literal: true

require_relative "../../../type"
require_relative "../../../reflection"
require_relative "../interface_shape"
require_relative "../../range_constant"

module Rigor
  module Inference
    module MethodDispatcher
      module RbsDispatch
        # ADR-116 WD14 (#3487, slice M3) — the class a receiver dispatches as: {.receiver_descriptor} projects a
        # `Rigor::Type` carrier onto `[class_name, kind, type_args]`, and {.build_type_vars} and
        # {.interface_type_vars} bind the class's or interface's type parameters to those arguments.
        # {.interface_method} reads an interface's declaration of a member. It names nothing of {RbsDispatch}.
        module ReceiverProjection
          # ADR-116 WD14 I6 — every `Rigor::Type` carrier `lib/rigor/type.rb` requires that {.receiver_descriptor}
          # has no arm for, with why it answers nil (the call declines this tier). Data only
          # `spec/rigor/inference/method_dispatcher/rbs_dispatch/receiver_projection_spec.rb` reads.
          DECLINED_CARRIERS = {
            "Top" => "`top` names no class, so no RBS member answers a call on it.",
            "Bot" => "`bot` has no value, so no call on it runs.",
            "Union" => "The tier's two entries ask per member (`dispatch_union`, `probe_block_param_types_union`).",
            "Interface" => "Only ever a `Dynamic`'s facet (ADR-130 WD1), read by the `Dynamic` arm.",
            "Intersection" => "Declines today; #3487's Q6 measures whether a call reaches the tier with one.",
            "App" => "Declines today; #3487's Q6 measures whether a call reaches the tier with one.",
            "Result" => "Declines today; #3487's Q6 measures whether a call reaches the tier with one.",
            "Maybe" => "Declines today; #3487's Q6 measures whether a call reaches the tier with one."
          }.freeze

          class << self
            # Maps a Rigor::Type receiver to a `[class_name, kind, type_args]` triple where `kind` is either
            # `:instance` or `:singleton` and `type_args` carries the receiver's generic instantiation (empty
            # for raw or singleton receivers, since `Singleton[Foo]` carries no generic args today). Returns
            # nil when the receiver does not correspond to a single concrete class.
            #
            # Slice 5 phase 1 projects Tuple/HashShape receivers to their underlying Array/Hash nominal so
            # dispatch reuses the generic-typed pipeline.
            def receiver_descriptor(receiver)
              case receiver
              when Type::Constant
                [receiver.value.class.name, :instance, constant_type_args(receiver)]
              when Type::Nominal
                [receiver.class_name, :instance, receiver.type_args]
              when Type::Singleton
                [receiver.class_name, :singleton, []]
              when Type::Tuple
                ["Array", :instance, tuple_type_args(receiver)]
              when Type::HashShape
                ["Hash", :instance, hash_shape_type_args(receiver)]
              when Type::DataInstance, Type::DataClass, Type::StructInstance, Type::StructClass
                member_carrier_descriptor(receiver)
              when Type::BoundMethod
                # `BoundMethod` is a precision-bearing alias for `Nominal[Method]`: it carries the
                # `(receiver, method_name)` binding that `MethodFolding.try_backward` consumes at
                # `.call` / `.()` / `[]`, but every other call site (`.owner` / `.name` / `.arity` / …) must
                # still resolve through Method's RBS contract. Routing here keeps reflective Method methods
                # working without forcing the carrier to collapse to a plain Nominal at construction.
                ["Method", :instance, []]
              when Type::Refined, Type::Difference
                # #533 — a refinement (`Refined`) or subtraction (`Difference` — `non-empty-string` is
                # `String − ""`) is a precision layer over its base; RBS method lookup erases to the base
                # carrier (`RUBY_VERSION != "1.0"` resolves through `String#!=` instead of declining the
                # whole dispatch to Dynamic). The refinement-aware promotions (`String#upcase` →
                # `uppercase-string`, …) run in their own catalog tier ABOVE this one, so they still win.
                receiver_descriptor(receiver.base)
              when Type::FloatRange
                # ADR-109 WD4 — a bounded Float is a Float for every method the fold tiers do not own.
                ["Float", :instance, []]
              when Type::IntegerRange
                # #842 — a bounded Integer is an Integer for every method the fold tiers
                # (ConstantFolding, ShapeDispatch#dispatch_integer_range) do not own.
                ["Integer", :instance, []]
              when Type::Dynamic
                facet_descriptor(receiver.static_facet)
              end
            end

            # A `Constant` carries a value, not a generic instantiation, so it binds no type arguments — except a
            # `Constant<Range>`, whose element type its literal endpoints state ({RangeConstant.element_type}).
            # Without it `Range[Elem]`'s `Elem` stayed unbound, so `(1..10).map { |n| n + 1 }` typed `n` as
            # `Dynamic[top]` and answered `Array[Dynamic[top]]` once the range was too long for the per-element fold.
            def constant_type_args(receiver)
              element = RangeConstant.element_type(receiver)
              element ? [element] : []
            end

            # Slice 4 phase 2d substitution map. Zips the class's declared type-parameter names against the
            # receiver's `type_args`. Returns an empty hash when either side is empty or when the receiver
            # carries MORE arguments than the class declares -- in every such case free variables in the
            # method's return type degrade to `Dynamic[Top]` per the translator's contract.
            #
            # Issue #1121 -- FEWER arguments than parameters is not a disagreement, it is the partial
            # application RBS itself licenses for a class whose trailing parameters declare a default:
            # `Enumerator::Lazy[out E, out R = void]` is spelled `Enumerator::Lazy[Elem]` by the very
            # signature that hands one back (`Enumerable#lazy: () -> Enumerator::Lazy[Elem]`). Withholding
            # the whole map there dropped the element binding on every lazy-enumerator receiver, so the
            # block parameter of `lazy.map { |x| … }` was `Dynamic[top]` and the chain could not recover the
            # element type. The supplied prefix MUST bind in declaration order and the omitted trailing names
            # stay unbound (`Dynamic[top]`), exactly as any other free variable does.
            def build_type_vars(environment, class_name, receiver_args)
              return NO_TYPE_VARS if receiver_args.empty?

              param_names = Rigor::Reflection.class_type_param_names(class_name, environment: environment)
              return NO_TYPE_VARS if param_names.empty?
              return NO_TYPE_VARS if receiver_args.size > param_names.size

              param_names.first(receiver_args.size).zip(receiver_args).to_h
            end

            # The shared empty substitution map: most receivers carry no type arguments, and the translator
            # only ever reads the map (#775).
            NO_TYPE_VARS = {}.freeze
            private_constant :NO_TYPE_VARS

            # The interface's declaration of `method_name`, or nil when it declares none.
            def interface_method(environment, name, method_name)
              environment.rbs_loader.interface_definition(name)&.methods&.[](method_name.to_sym)
            end

            # The interface's own type parameters bound to the value's type arguments, as {.build_type_vars} binds a
            # class's: a parameter left unbound (a defaulted one) reads `Dynamic[top]`.
            def interface_type_vars(environment, name, receiver_args)
              return NO_TYPE_VARS if receiver_args.empty?

              param_names = environment.rbs_loader.interface_definition(name)&.type_params || []
              return NO_TYPE_VARS if param_names.empty? || receiver_args.size > param_names.size

              param_names.first(receiver_args.size).zip(receiver_args).to_h
            end

            private

            # A `Dynamic`'s facet names what the facet names, and a `Rigor::Plugin` interface facet names the interface
            # (ADR-130 WD3), unless dispatch is switched off, where it names nothing, as `top` does.
            def facet_descriptor(facet)
              return receiver_descriptor(facet) unless facet.is_a?(Type::Interface)

              [facet.name, :interface, facet.type_args] if InterfaceShape.dispatch?
            end

            # ADR-48 — project a `Data`/`Struct` member carrier to its tagging class (or the `Data`/`Struct`
            # supertype) so non-member calls (`inspect`, `==`, `frozen?`, ...) resolve through RBS rather
            # than mis-firing undefined-method. Precise member reads were already folded by DataFolding /
            # StructFolding above this tier.
            def member_carrier_descriptor(receiver)
              case receiver
              when Type::DataInstance then [receiver.class_name || "Data", :instance, []]
              when Type::DataClass then [receiver.class_name || "Data", :singleton, []]
              when Type::StructInstance then [receiver.class_name || "Struct", :instance, []]
              when Type::StructClass then [receiver.class_name || "Struct", :singleton, []]
              end
            end

            def tuple_type_args(tuple)
              return [] if tuple.elements.empty?

              [Type::Combinator.union(*tuple.elements)]
            end

            # An open shape's unseen keys may hold any value (rbs-erasure.md § *Open shapes with extra-value
            # bounds*), so its projection carries a `Dynamic[top]` arm on both sides. Without it every read the
            # shape tier does not answer — a non-literal key, a `Union` member it defers on — took the known values
            # for a key outside them: `h = { a: 1 }; h.default = 0 if flag; h[:b] == 1` folded always-truthy.
            def hash_shape_type_args(shape)
              return [] if shape.pairs.empty?

              key_types = shape.pairs.keys.map { |k| Type::Combinator.constant_of(k) }
              value_types = shape.pairs.values
              if shape.open?
                key_types += [Type::Combinator.untyped]
                value_types += [Type::Combinator.untyped]
              end
              [
                Type::Combinator.union(*key_types),
                Type::Combinator.union(*value_types)
              ]
            end
          end
        end
      end
    end
  end
end
