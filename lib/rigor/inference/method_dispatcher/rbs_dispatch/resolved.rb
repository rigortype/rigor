# frozen_string_literal: true

require_relative "../../../type"
require_relative "../argument_nodes"
require_relative "../self_substitute"

module Rigor
  module Inference
    module MethodDispatcher
      module RbsDispatch
        # ADR-116 WD14 (#3487, slice F1) — what one path of the RBS tier resolved a call to: the declaration it
        # looked up, the class and kind it dispatches as, the `self` and `instance` its RBS reads, the receiver's
        # type-variable map, and the two facts of the call node the selector reads (`keywords_last`, `splats`).
        #
        # Each path builds its own value with its own builder, and nothing is shared but the class:
        #
        # - {.for_return}, built by the return path after its member declines and its return-override exit, so a
        #   decline or an override allocates none. `self` is the caller's override, else {SelfSubstitute}'s answer
        #   for the call's block, else the class.
        # - {.for_block}, built by the block-parameter probe after its own lookup. It asks none of the return path's
        #   declines, so a block still binds on an `inferred-return`, overridden or private member. `self` is what
        #   RBS `self` reads in a block parameter, replaced by the receiver's own type arguments when
        #   {SelfSubstitute} keeps them for a call with no block (#1130).
        #
        # The two verdicts can differ through `SelfSubstitute::COLLECTION_ADDERS`, so the value holds the `self_type`
        # each path settled on, never a verdict. `reach_self` is the `self` {OverloadReach} reads an overload's
        # parameters with, which is the return path's whichever path asks (ADR-140 WD2); the block probe's `self_type`
        # differs from it where a block parameter keeps the receiver's value-pinned type arguments. It holds no argument
        # list, block type or `block_required`: a distributed call reads each argument list on its own.
        #
        # A plain class that freezes itself, as {CallContext} is (ADR-116 WD12), built once per dispatch and once per
        # probe. `new` is private so only the builders construct it, and private `new` costs the keyword form its
        # `opt_new` fast path: on Ruby 4.0.5 a keyword `new` that is private allocates the keyword Hash beside the value
        # (two objects per build, where a public one allocates one), so the fields go to `new` positionally (one).
        class Resolved
          attr_reader :definition, :class_name, :kind, :method_name, :self_type, :instance_type, :type_vars,
                      :environment, :scope, :call_node, :keywords_last, :splats, :reach_self

          class << self
            # The return path's value. `descriptor` is {ReceiverProjection.receiver_descriptor}'s
            # `[class_name, kind, receiver_args]`; `context` supplies the method name, the call's block, the
            # environment, scope and call node; `args` is the call's argument list.
            def for_return(definition, descriptor, receiver, type_vars, context, args, self_type_override)
              class_name, kind, receiver_args = descriptor
              instance_type = Type::Combinator.nominal_of(class_name)
              # `self_type_override` lets the user-class fallback path preserve the ORIGINAL receiver as the
              # substitute for `Bases::Self`, so `Kernel#dup: () -> self` resolved through the Object fallback
              # returns the caller's type, not Object. Without one, the receiver's type-argument-bearing projection
              # stands in ({SelfSubstitute}, #1092).
              self_type = self_type_override ||
                          SelfSubstitute.for(receiver, receiver_args, context.method_name, args, context.block_type) ||
                          (kind == :singleton ? Type::Combinator.singleton_of(class_name) : instance_type)
              assemble(definition, descriptor, self_type, self_type, instance_type, type_vars, context, args)
            end

            # The block-parameter probe's value; the arguments are {.for_return}'s, less the override.
            def for_block(definition, descriptor, receiver, type_vars, context, args)
              class_name, kind, receiver_args = descriptor
              instance_type = Type::Combinator.nominal_of(class_name)
              self_type = reach_self = block_self_type(kind, class_name, instance_type, receiver)

              # Issue #1130 — a block parameter that receives `self` (`Object#tap` yields it) must see the
              # receiver's type arguments through the SAME {SelfSubstitute} verdict the return path applies
              # (#1092), so `ints.tap { |a| }` binds `a` to `Array[Integer]` rather than the raw `Array`.
              # The block path reuses only the keep-vs-degrade verdict, NOT the return path's value-pin
              # widening: the block parameter is a destructure source, so the receiver's OWN type arguments
              # (pinned constants included — `[1, 2].tap { |a, b| }` auto-splats the element union
              # `1 | 2` per slot, the parity an explicit `a, b = [1, 2]` gets) are the substitution the
              # binder should see. A verdict decline (an element-changing mutator like `map!`) keeps the
              # raw nominal, so that receiver's block parameter still arrives without its type arguments.
              method_name = context.method_name
              substitute = SelfSubstitute.for(receiver, receiver_args, method_name, args, nil)
              if substitute
                self_type = Type::Combinator.nominal_of(class_name, type_args: receiver_args)
                # The return path's verdict knows the call has a block, which a collection adder's turns on.
                reach_self = substitute unless SelfSubstitute::COLLECTION_ADDERS.include?(method_name)
              end
              assemble(definition, descriptor, self_type, reach_self, instance_type, type_vars, context, args)
            end

            private :new

            private

            # The call node's facts are read against the call's own argument list, `context.args`. A different
            # `args` is {SplatArity.tuple_expansion}'s (#1813): its splats are spelled out, so it has none, and its
            # last entry is still the call's keyword hash when the call ends in one.
            # rubocop:disable-next Metrics/ParameterLists -- what the two builders settled, with no carrier of its own
            def assemble(definition, descriptor, self_type, reach_self, instance_type, type_vars, context, args)
              class_name, kind, = descriptor
              call_node = context.call_node
              node_args = context.args || args
              splats = args.equal?(node_args) ? splat_indices(call_node, args) : nil
              # Positional, in `initialize`'s order: a keyword call to the private `new` allocates a Hash per value.
              new(
                definition, class_name, kind, context.method_name, self_type, instance_type, type_vars,
                context.environment, context.scope, call_node, ArgumentNodes.keyword_hash_last?(call_node, node_args),
                splats, facet(reach_self)
              )
            end

            # Selection reads the static facet of a `Dynamic` self (#1092), which is a return-side answer.
            def facet(self_type) = self_type.is_a?(Type::Dynamic) ? self_type.static_facet : self_type

            # What RBS `self` reads in a block parameter of the member: the class's instance or singleton, and inside
            # an interface member the receiver (ADR-130 WD1).
            def block_self_type(kind, class_name, instance_type, receiver)
              case kind
              when :singleton then Type::Combinator.singleton_of(class_name)
              when :interface then receiver
              else instance_type
              end
            end

            # Issue #1801 — the indices of `args` the call passes as splat arguments (`f(*xs, k: 1)`), whose
            # positional count is not known statically, or nil without one. As for {ArgumentNodes.keyword_hash_last?},
            # only a call whose node's arguments are exactly `args` answers.
            def splat_indices(call_node, args)
              return nil if args.empty? || !call_node.respond_to?(:arguments)

              arguments = call_node.arguments&.arguments
              return nil if arguments.nil? || arguments.size != args.size || arguments.none?(Prism::SplatNode)

              arguments.each_index.select { |index| arguments[index].is_a?(Prism::SplatNode) }
            end
          end

          # rubocop:disable Metrics/ParameterLists -- the value's fields, built only by the two builders above.
          def initialize(definition, class_name, kind, method_name, self_type, instance_type, type_vars,
                         environment, scope, call_node, keywords_last, splats, reach_self)
            # rubocop:enable Metrics/ParameterLists
            @definition = definition
            @class_name = class_name
            @kind = kind
            @method_name = method_name
            @self_type = self_type
            @instance_type = instance_type
            @type_vars = type_vars
            @environment = environment
            @scope = scope
            @call_node = call_node
            @keywords_last = keywords_last
            @splats = splats
            @reach_self = reach_self
            freeze
          end

          # The `self` overload selection and receiver affinity read: a `Dynamic` self (#1092) is a return-side
          # answer, so selection reads its static facet.
          def selector_self = @self_type.is_a?(Type::Dynamic) ? @self_type.static_facet : @self_type
        end
      end
    end
  end
end
