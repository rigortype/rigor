# frozen_string_literal: true

require "prism"

require_relative "../type"
require_relative "dynamic_origin"
require_relative "remover_holder_scan"
require_relative "../effects/object_effects"
# `Narrowing` is resolved at call time: requiring it here closes a load cycle through `KeyPresenceGuard`.

module Rigor
  module Inference
    # Issue #2608 — a collection remover or filter narrows its receiver's element (or Hash key / value) type by what
    # Ruby guarantees it removed, where that is provable from the call alone:
    #
    # - `Array#compact!` / `Hash#compact!` drop `nil` from the element / value;
    # - `Array#delete(nil)` / `Set#delete(nil)` / `Set#delete?(nil)` drop `nil` from the element, and `Hash#delete(nil)`
    #   drops it from the key, given a literal `nil`;
    # - `reject!` / `delete_if` keep the elements the block answers falsey for, and `select!` / `filter!` / `keep_if`
    #   the ones it answers truthy for. The block's one expression is read by the engine's own predicate narrowing
    #   ({Narrowing.predicate_scopes}) with its parameter bound to the element (the Hash `|k, v|` form binds both), and
    #   the surviving element is that parameter's binding on the matching edge. `&:nil?`, `{ _1.nil? }` and
    #   `{ it.nil? }` read as `{ |x| x.nil? }`;
    # - a closed `HashShape` loses the key a literal `delete(:k)` names;
    # - `shift` / `pop` on an Array literal still read element by element drops `nil` when every `nil` of it sat at the
    #   end the call takes off ({.takes_last_nil?}, #4185).
    #
    # Everything else (`pop` and `shift` on any other carrier, `slice!`, `subtract`, `delete` of a non-literal, a block
    # whose predicate the narrowing does not read) answers `nil`: which members remain is not provable, and the caller
    # keeps its reading.
    #
    # Issue #4185 — `reject` with a `nil?` test answers a new carrier without the `nil`s ({NilTest.reject_result}),
    # whatever its receiver. A project or refinement that redefines the remover on the carrier, or `nil?` on
    # `NilClass`, keeps the ordinary reading of either form.
    #
    # Only a receiver that is itself a local read narrows, and only when no other holder in its body may write the
    # object ({RemoverHolderScan}): the narrowing is a fact about the object. A receiver selecting among bindings
    # (`(f ? a : b).compact!`) mutates one of them, and narrowing every candidate would drop a member from the one the
    # call never touched. An instance variable never narrows: any method, or any object that holds it, can write it.
    module RemoverNarrowing
      NIL_REJECTORS = Ractor.make_shareable(Rigor::Effects::ObjectEffects.selector_set(:nil_rejectors))
      NIL_LITERAL_DELETERS = Ractor.make_shareable(Rigor::Effects::ObjectEffects.selector_set(:nil_literal_deleters))
      FALSEY_KEEPERS = Ractor.make_shareable(Rigor::Effects::ObjectEffects.selector_set(:falsey_keepers))
      TRUTHY_KEEPERS = Ractor.make_shareable(Rigor::Effects::ObjectEffects.selector_set(:truthy_keepers))
      END_REMOVERS = Ractor.make_shareable(Rigor::Effects::ObjectEffects.selector_set(:end_removers))
      CANDIDATES = (NIL_REJECTORS | NIL_LITERAL_DELETERS | FALSEY_KEEPERS | TRUTHY_KEEPERS | END_REMOVERS).freeze
      NARROWING_RECEIVERS = [Prism::LocalVariableReadNode].freeze
      CARRIERS = %w[Array Hash Set].freeze
      # Nodes that make a one-expression block's value something other than its predicate, or rebind a parameter.
      OPAQUE_BLOCK_NODES = [
        Prism::NextNode, Prism::BreakNode, Prism::ReturnNode, Prism::RedoNode, Prism::RetryNode, Prism::YieldNode,
        Prism::LocalVariableWriteNode, Prism::LocalVariableOperatorWriteNode, Prism::LocalVariableOrWriteNode,
        Prism::LocalVariableAndWriteNode, Prism::LocalVariableTargetNode
      ].freeze
      private_constant :NIL_REJECTORS, :NIL_LITERAL_DELETERS, :FALSEY_KEEPERS, :TRUTHY_KEEPERS, :END_REMOVERS,
                       :NARROWING_RECEIVERS, :CARRIERS, :OPAQUE_BLOCK_NODES

      module_function

      # Whether `call_node` may narrow its receiver at all: a cheap syntactic gate for {.narrow}.
      def candidate?(call_node)
        CANDIDATES.include?(call_node.name) && NARROWING_RECEIVERS.any? { |klass| call_node.receiver.is_a?(klass) }
      end

      # Whether `call_node` removes top-level `nil`s and nothing its members hold, so only another holder of the
      # collection itself can undo it ({RemoverHolderScan::NilRemoval}).
      def nil_remover?(call_node)
        name = call_node.name
        return true if NIL_REJECTORS.include?(name) || END_REMOVERS.include?(name)
        return nil_argument?(call_node) if NIL_LITERAL_DELETERS.include?(name)

        FALSEY_KEEPERS.include?(name) && !NilTest.position(call_node.block).nil?
      end

      def end_remover?(call_node) = END_REMOVERS.include?(call_node.name)

      # Whether the argumentless `shift` or `pop` `call_node` leaves the tuple `type` no element that may be `nil`.
      def takes_last_nil?(type, call_node)
        return false unless type.is_a?(Type::Tuple) && call_node.arguments.nil?

        kept = call_node.name == :shift ? type.elements.drop(1) : type.elements[0...-1]
        kept.all? { |element| Narrowing.narrow_non_nil(element) == element }
      end

      # Whether Ruby's own remover runs on a receiver of type `type`, with Ruby's own `nil?` where its block tests that.
      def core_remover?(type, call_node, scope)
        members_of(type).all? do |member|
          class_name = carrier_name(member)
          class_name.nil? || !UnmodelledUse.project_definer?(scope, class_name, call_node.name)
        end && NilTest.core?(call_node.block, scope)
      end

      def carrier_name(type)
        type.is_a?(Type::Nominal) && type.class_name == "Set" ? "Set" : UnmodelledUse.carrier_class(type)
      end

      # Whether `type` is a core collection in every member.
      def carriers?(type) = members_of(type).all? { |member| CARRIERS.include?(carrier_name(member)) }

      # Whether `selector` on a receiver of type `type` runs a core collection's own method.
      def core_call?(type, selector, scope)
        carriers?(type) && members_of(type).none? do |member|
          class_name = carrier_name(member)
          UnmodelledUse.project_definer?(scope, class_name, selector) ||
            signed_outside_core?(scope, class_name, selector)
        end
      end

      # Whether only a signature outside Ruby's own declares `selector`.
      def signed_outside_core?(scope, class_name, selector)
        scope.environment&.rbs_loader&.instance_method_declared_outside_core?(class_name, selector)
      end

      # The closed `HashShape` `shape` without the key a literal `delete(:k)` names, or `nil` when the call is no such
      # delete or the shape is open (an unseen key may be the one deleted, and the opened default reads it back).
      def narrow_shape(shape, call_node)
        return nil unless shape.is_a?(Type::HashShape) && shape.closed? && call_node.name == :delete

        key = literal_key(single_argument(call_node))
        return nil if key.equal?(NO_KEY)
        return shape unless shape.pairs.key?(key)
        return nil if shape.read_only_key?(key)

        Type::Combinator.hash_shape_of(
          shape.pairs.except(key),
          required_keys: shape.required_keys - [key], optional_keys: shape.optional_keys - [key],
          read_only_keys: shape.read_only_keys, extra_keys: :closed
        )
      end

      # `type` with each Array / Hash / Set member narrowed by what `call_node` removes, member-wise through a union.
      # `nil` when the call narrows no member (it is no exact remover for the member's class, or its block predicate
      # says nothing about the element). A member the call answers for without change (`compact!` on `Array[Integer]`)
      # still counts as answered: the caller then keeps the precise reading rather than a floored one. With `gradual`,
      # each type argument the call changes also takes the `Dynamic[top]` floor: another holder may put the `nil` back
      # unseen.
      def narrow(type, call_node, scope, gradual: false)
        answered = false
        members = members_of(type).map do |member|
          narrowed = narrow_member(member, call_node, scope)
          next member if narrowed.nil?

          answered = true
          gradual ? soften(member, narrowed) : narrowed
        end
        answered ? Type::Combinator.union(*members) : nil
      end

      def soften(member, narrowed)
        args = member.type_args.zip(narrowed.type_args).map do |before, after|
          next after if before == after

          Type::Combinator.union(after, DynamicOrigin.untyped(DynamicOrigin::WITHHELD_MUTATION_FLOOR))
        end
        Type::Combinator.nominal_of(narrowed.class_name, type_args: args)
      end

      def members_of(type)
        type.is_a?(Type::Union) ? type.members : [type]
      end

      def narrow_member(member, call_node, scope)
        return nil unless member.is_a?(Type::Nominal) && CARRIERS.include?(member.class_name)

        args = member.type_args
        case member.class_name
        when "Hash" then args.size == 2 ? narrow_hash(member, call_node, scope) : nil
        else args.size == 1 ? narrow_elements(member, call_node, scope) : nil
        end
      end

      def narrow_elements(member, call_node, scope)
        element = member.type_args.first
        # {.takes_last_nil?} has vouched for the call.
        narrowed = Narrowing.narrow_non_nil(element) if end_remover?(call_node)
        narrowed ||=
          case call_node.name
          when :compact! then Narrowing.narrow_non_nil(element)
          when :delete, :delete? then nil_argument?(call_node) ? Narrowing.narrow_non_nil(element) : nil
          else block_narrowed(call_node, scope, [element])&.first
          end
        usable?(narrowed) ? Type::Combinator.nominal_of(member.class_name, type_args: [narrowed]) : nil
      end

      def narrow_hash(member, call_node, scope)
        key, value = member.type_args
        narrowed =
          case call_node.name
          when :compact! then [key, Narrowing.narrow_non_nil(value)]
          when :delete then nil_argument?(call_node) ? [Narrowing.narrow_non_nil(key), value] : nil
          when :delete? then nil
          else block_narrowed(call_node, scope, [key, value])
          end
        narrowed&.all? { |arg| usable?(arg) } ? Type::Combinator.nominal_of("Hash", type_args: narrowed) : nil
      end

      # A parameter narrowed to `bot` (`select! { |x| x.nil? }` on `Array[Integer]`) says the carrier is empty; that
      # is left to the caller's reading rather than spelled as `Array[bot]`.
      def usable?(type)
        !type.nil? && !type.is_a?(Type::Bot)
      end

      def nil_argument?(call_node)
        single_argument(call_node).is_a?(Prism::NilNode)
      end

      def single_argument(call_node)
        arguments = call_node.arguments&.arguments
        arguments&.size == 1 ? arguments.first : nil
      end

      NO_KEY = Object.new.freeze
      private_constant :NO_KEY

      def literal_key(node)
        case node
        when Prism::SymbolNode then node.unescaped.to_sym
        else NO_KEY
        end
      end

      # The block parameters' types on the edge that keeps an element, or `nil` when the call has no block the
      # narrowing reads: one expression, no jump or local write, explicit required parameters matching the carrier
      # (`|x|` for an element, `|k, v|` for a Hash pair), and a predicate that narrows one of them on some edge.
      def block_narrowed(call_node, scope, types)
        keep = keep_edge(call_node.name)
        return nil if keep.nil?

        block = call_node.block
        arity, position = NilTest.position(block)
        return nil_tested(types, position, keep) if arity == types.size
        return nil unless block.is_a?(Prism::BlockNode) && block.parameters.is_a?(Prism::BlockParametersNode)

        names = parameter_names(block.parameters)
        names = nil unless names&.size == types.size
        predicate = names && block_predicate(block)
        return nil if predicate.nil?

        predicate_narrowed(predicate, scope, names, types, keep)
      end

      def keep_edge(method_name)
        if FALSEY_KEEPERS.include?(method_name) then :falsey
        elsif TRUTHY_KEEPERS.include?(method_name) then :truthy
        end
      end

      def nil_tested(types, position, keep)
        tested = types[position]
        kept = keep == :falsey ? Narrowing.narrow_non_nil(tested) : Narrowing.narrow_nil(tested)
        types.each_with_index.map { |type, index| index == position ? kept : type }
      end

      # The names of a block's parameters when each is a plain required one.
      def parameter_names(parameters)
        list = parameters.parameters
        return nil if list.nil? || !simple_parameters?(list)
        return nil unless list.requireds.all?(Prism::RequiredParameterNode)

        list.requireds.map(&:name)
      end

      def simple_parameters?(list)
        list.optionals.empty? && list.rest.nil? && list.posts.empty? && list.keywords.empty? &&
          list.keyword_rest.nil? && list.block.nil?
      end

      def block_predicate(block)
        body = block.body
        return nil unless body.is_a?(Prism::StatementsNode) && body.body.size == 1

        statement = body.body.first
        opaque?(statement) ? nil : statement
      end

      def opaque?(node)
        return true if OPAQUE_BLOCK_NODES.any? { |klass| node.is_a?(klass) }

        node.compact_child_nodes.any? { |child| opaque?(child) }
      end

      def predicate_narrowed(predicate, scope, names, types, keep)
        bound = names.zip(types).reduce(scope) { |acc, (name, type)| acc.with_local(name, type) }
        truthy, falsey = Narrowing.predicate_scopes(predicate, bound)
        read = ->(edge) { names.map { |name| edge.local(name) || bound.local(name) } }
        entry_types = read.call(bound)
        truthy_types = read.call(truthy)
        falsey_types = read.call(falsey)
        return nil if truthy_types == entry_types && falsey_types == entry_types

        keep == :truthy ? truthy_types : falsey_types
      end
    end
  end
end

require_relative "remover_narrowing/nil_test"
require_relative "remover_narrowing/stored_nil"
