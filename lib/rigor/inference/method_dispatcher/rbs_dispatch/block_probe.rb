# frozen_string_literal: true

require_relative "../../../type"
require_relative "../../../environment/skeleton_classes"
require_relative "../../rbs_type_translator"
require_relative "../../block_signature"
require_relative "../class_keyed_block_params"
require_relative "../interface_shape"
require_relative "../overload_reach"
require_relative "../splat_arity"
require_relative "../type_var_shadowing"
require_relative "method_lookup"
require_relative "receiver_projection"
require_relative "resolved"
require_relative "reach"
require_relative "../../source_definers"
require_relative "type_var_binding"

module Rigor
  module Inference
    module MethodDispatcher
      module RbsDispatch
        # ADR-116 WD14 (#3487, slice P1) — the block-parameter probe (Phase C sub-phase 1): the positional block
        # parameters, or the whole {BlockSignature}, that the overloads the call reached declare: {OverloadReach}'s
        # walk (ADR-140), or {Reach.block_reach} for a call with a keyword hash or a splat. Each union member and the
        # one reached overload answer alone; several reached overloads answer only what they all declare alike. It
        # builds its own `Resolved` ({Resolved.for_block}) after its own lookup and names none of the return path's
        # member declines. It names {MethodLookup}, {ReceiverProjection}, {Resolved}, {Reach} and {TypeVarBinding} of
        # the tier, never {RbsDispatch} itself.
        module BlockProbe
          class << self
            # `signature` answers the whole {BlockSignature} instead of the positional list (issue #3265); a probe with
            # no information answers `[]` either way. As on the return path, `context` supplies the method name,
            # environment, scope and call node, and the receiver and argument list are passed on their own.
            def probe_block_param_types(context, signature)
              # Issue #1813 — a splat of a known tuple is spelled out, as on the return path.
              given = context.args || []
              args = SplatArity.tuple_expansion(context.call_node, given, context.scope) || given
              receiver = context.receiver
              case receiver
              when Type::Union
                probe_block_param_types_union(receiver, args, context, signature)
              else
                probe_block_param_types_one(receiver, args, context, signature)
              end
            end

            private

            # For a union receiver we keep the conservative answer: only return block param types when every
            # member resolves the same arity and types (otherwise the call sites would have to thread
            # per-member binders, which the slice does not support yet). Mismatches degrade to the empty
            # array so the binder defaults all params to Dynamic[Top].
            def probe_block_param_types_union(receiver, args, context, signature)
              results = receiver.members.map do |member|
                probe_block_param_types_one(member, args, context, signature)
              end
              return [] if results.empty?
              return [] unless results.all? { |r| VaryingBlockSupply.agree?(r, results.first) }

              results.first
            end

            def probe_block_param_types_one(receiver, args, context, signature)
              method_name = context.method_name
              environment = context.environment
              receiver = ArithmeticSequenceElements.element_receiver(receiver, method_name, environment, block: true) ||
                         receiver
              descriptor = ReceiverProjection.receiver_descriptor(receiver)
              return [] unless descriptor

              class_name, kind, receiver_args = descriptor
              args = context.args || [] if kind == :interface
              method_definition = probe_definition(environment, class_name, kind, method_name, args, context)
              return [] unless method_definition

              type_vars =
                if kind == :interface
                  ReceiverProjection.interface_type_vars(environment, class_name, receiver_args)
                else
                  ReceiverProjection.build_type_vars(environment, class_name, receiver_args)
                end
              resolved = Resolved.for_block(method_definition, descriptor, receiver, type_vars, context, args)
              params = extract_block_param_types(resolved, args, signature)
              return params if signature

              ClassKeyedBlockParams.rebind(method_definition, method_name, args, params)
            rescue StandardError
              []
            end

            # The declaration the block-parameter probe reads. On an interface value a block literal binds its
            # parameters through the overloads that take the call's shape, as the call's return does (ADR-130 WD3,
            # `RbsDispatch.dispatch_interface`). The lookup is not given the call node, as the return path's is (Q5).
            def probe_definition(environment, class_name, kind, method_name, args, context)
              unless kind == :interface
                definition = MethodLookup.lookup_method(environment, class_name, kind, method_name, context.scope)
                # Issue #4310 — as the return path does, so `Gem::Package.open { |pkg| }` binds no `Kernel#open` IO.
                skeleton = definition && Environment::SkeletonClasses
                           .unreachable_inherited?(definition, class_name, context.call_node, environment.rbs_loader)
                return skeleton ? nil : definition
              end

              declared = ReceiverProjection.interface_method(environment, class_name, method_name)
              declared && InterfaceShape.accepting(declared, args, block: true, call_node: context.call_node)
            end

            # The block parameters of the overloads the call reached, a keyword hash or a splat through
            # {Reach.block_reach} until ADR-140's S7: the one overload the call selected, with its `singleton(T)`
            # variables bound from the arguments, or what every reached overload declares alike. Nothing reached, or no
            # sound narrower reading ({Reach::OVER_LIMIT}), is no information (`[]`).
            def extract_block_param_types(resolved, args, signature)
              return reached_block_params(resolved, args, signature) unless resolved.keywords_last || resolved.splats

              reached = Reach.block_reach(resolved, args)
              return [] if reached.equal?(Reach::UNMATCHED) || reached.equal?(Reach::OVER_LIMIT)
              return agreed_block_params(reached, resolved, signature) if reached.is_a?(Array)

              block_params_of(reached, resolved, singleton_type_vars(reached, resolved, args), signature) || []
            end

            # ADR-140 WD3's block answer over {OverloadReach}'s walk: what every reached overload declares alike, each
            # with its `singleton(T)` variables bound from the arguments that reach it, or no information (`[]`). A
            # parameter keyed on the class argument is rebound before the overloads are compared, so the other
            # parameters `Base.node_rule`'s overloads declare alike stay bound.
            def reached_block_params(resolved, args, signature)
              sole = OverloadReach.sole_without_arguments(resolved.definition) if args.empty?
              return block_params_of(sole, resolved, resolved.type_vars, signature) || [] if sole

              reached = OverloadReach.reach(resolved.definition, args, reach_call(resolved))
              reached.block_answer do |method_type, given|
                params = block_params_of(method_type, resolved, singleton_type_vars(method_type, resolved, given),
                                         signature)
                next params if signature || params.nil?

                ClassKeyedBlockParams.rebind(resolved.definition, resolved.method_name, args, params)
              end || []
            end

            def reach_call(resolved)
              OverloadReach::Call.new(
                resolved.environment, resolved.reach_self, resolved.instance_type, resolved.type_vars, true, false, nil,
                SourceDefiners.reader(resolved.scope)
              )
            end

            def singleton_type_vars(method_type, resolved, args)
              TypeVarBinding.compose_singleton_arg_type_vars(
                method_type, shadowed_type_vars(method_type, resolved), args, resolved.environment,
                scope: resolved.scope, call_node: resolved.call_node,
                call_site: [resolved.class_name, resolved.method_name, resolved.kind]
              )
            end

            # The block parameters every overload in `matches` declares alike, or no information (`[]`).
            def agreed_block_params(matches, resolved, signature)
              answers = matches.uniq.map do |method_type|
                block_params_of(method_type, resolved, shadowed_type_vars(method_type, resolved), signature)
              end
              answers.first && answers.all? { |a| VaryingBlockSupply.agree?(a, answers.first) } ? answers.first : []
            end

            # The receiver's map as `method_type`'s block is read: the return path's rule, so the block of
            # `[T] (String) { (T) -> void }` on a `Box[Integer]` yields no `Integer` (#4080).
            def shadowed_type_vars(method_type, resolved)
              TypeVarShadowing.shadow(method_type, resolved.type_vars)
            end

            def block_params_of(method_type, resolved, type_vars, signature)
              block = method_type.respond_to?(:block) ? method_type.block : nil
              return nil unless block

              translate = signature ? :translate_block_signature : :translate_block_positional_params
              send(
                translate,
                block,
                self_type: resolved.self_type,
                instance_type: resolved.instance_type,
                type_vars: own_variables_shadowed(method_type, type_vars, resolved.type_vars),
                alias_expander: resolved.environment.rbs_loader
              )
            end

            # The method's own type variables shadow the receiver class's of the same name: `[U]` on
            # `Enumerable#each_with_object` is not `Hash`'s `U`. A name the method declares keeps a binding only
            # when its arguments bound it (`singleton(T)` from a class argument), which replaces the receiver's
            # entry; one still holding the receiver's entry is unbound, so its parameter reads `Dynamic[top]`.
            def own_variables_shadowed(method_type, type_vars, receiver_vars)
              own = method_type.respond_to?(:type_params) ? method_type.type_params.map(&:name) : []
              captured = own.select { |name| receiver_vars.key?(name) && type_vars[name].equal?(receiver_vars[name]) }
              captured.empty? ? type_vars : type_vars.except(*captured)
            end

            # `RBS::Types::Block#type` is normally an `RBS::Types::Function` carrying the block's parameter
            # list; some signatures use `RBS::Types::UntypedFunction` (a `(?)` block) which exposes no
            # parameter types -- we treat it as "no information" and return an empty array so the binder
            # defaults every slot. The answer is the `required + optional` list, as a {VaryingBlockSupply} when the
            # block is yielded a varying number of values (issue #3533).
            def translate_block_positional_params(block, self_type:, instance_type:, type_vars:, alias_expander: nil)
              fun = block.type
              return [] unless fun.respond_to?(:required_positionals)

              translate = lambda do |param|
                RbsTypeTranslator.translate(param.type, self_type:, instance_type:, type_vars:, alias_expander:)
              end
              VaryingBlockSupply.of(fun, (fun.required_positionals + fun.optional_positionals).map(&translate))
            end

            # Issue #3265 — the block's whole positional list, for a caller that binds by how many values the block
            # receives (`for a, *s in e`), which the required-and-optional list above cannot tell.
            def translate_block_signature(block, self_type:, instance_type:, type_vars:, alias_expander: nil)
              fun = block.type
              return [] unless fun.respond_to?(:required_positionals)

              translate = lambda do |param|
                RbsTypeTranslator.translate(param.type, self_type:, instance_type:, type_vars:, alias_expander:)
              end
              BlockSignature.new(
                required: fun.required_positionals.map(&translate),
                optional: fun.optional_positionals.map(&translate),
                rest: fun.rest_positionals && translate.call(fun.rest_positionals),
                trailing: fun.trailing_positionals.map(&translate),
                keywords: !(fun.required_keywords.empty? && fun.optional_keywords.empty? && fun.rest_keywords.nil?)
              )
            end
          end
        end
      end
    end
  end
end
