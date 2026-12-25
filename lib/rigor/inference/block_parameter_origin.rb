# frozen_string_literal: true

require "prism"

require_relative "../source/node_walker"
require_relative "../type"
require_relative "closed_block"
require_relative "mutation_widening"
require_relative "receiver_alias"

module Rigor
  module Inference
    # Issue #4226 — which of a block's parameters can never hold the receiver or one of its elements, so a mutation
    # through one leaves the receiver's literal element type alone. {DeepErasure.widen_element_aliases} otherwise
    # counts every parameter name. Two parameters qualify, on a receiver of a core collection type:
    #
    # - the index of `each_with_index` / `with_index`, an Integer, when the two parameters have different names, the
    #   block never rebinds it, and every mutation rooted at it goes through plain calls only (no block, and no
    #   argument but an integer literal);
    # - the memo of `each_with_object` / `with_object` / `inject` / `reduce`, when the memo argument is a new empty
    #   object written at the call, every element of the receiver is of a class nothing mutates, and the block is
    #   closed ({ClosedBlock}). `inject` / `reduce` must also answer the memo itself or a new empty object on every
    #   path, which is the next memo.
    #
    # Syntactic, never an alias analysis: every doubt keeps the parameter, which widens, since a lost literal costs
    # less than a stale one.
    module BlockParameterOrigin
      NO_NAMES = [].freeze
      INDEX_CALLS = %i[each_with_index with_index].freeze
      SECOND_MEMO_CALLS = %i[each_with_object with_object].freeze
      FIRST_MEMO_CALLS = %i[inject reduce].freeze
      CORE_COLLECTIONS = %w[Array Hash Set Range].freeze
      NEW_OBJECT_CLASSES = %i[Array Hash Set String].freeze
      private_constant :NO_NAMES, :INDEX_CALLS, :SECOND_MEMO_CALLS, :FIRST_MEMO_CALLS, :CORE_COLLECTIONS,
                       :NEW_OBJECT_CLASSES

      module_function

      # The names of `call_node`'s block parameters that cannot be the receiver or one of its elements, `scope` being
      # the one whose bindings the widening rewrites, and `block_scope` answering the block's entry scope, without
      # which no memo qualifies.
      def non_elements(call_node, scope, block_scope: nil)
        block = call_node.block
        return NO_NAMES unless block.is_a?(Prism::BlockNode) && block.body

        name = call_node.name
        if INDEX_CALLS.include?(name)
          index_parameter(call_node, block, scope)
        elsif SECOND_MEMO_CALLS.include?(name)
          memo_parameter(call_node, block, scope, block_scope, position: 1)
        elsif FIRST_MEMO_CALLS.include?(name)
          memo_parameter(call_node, block, scope, block_scope, position: 0)
        else
          NO_NAMES
        end
      end

      def index_parameter(call_node, block, scope)
        param = positional_parameter(block, 1)
        return NO_NAMES unless param && distinct_names?(block) &&
                               receiver_types(call_node.receiver, scope).all? { |type| core_collection?(type) }

        binds_name?(block.body, param) || !plain_chains?(block.body, param) ? NO_NAMES : [param]
      end

      def memo_parameter(call_node, block, scope, block_scope, position:)
        param = positional_parameter(block, position)
        arguments = call_node.arguments&.arguments
        return NO_NAMES unless block_scope && param && distinct_names?(block) && arguments&.size == 1

        memo_class = empty_object_class(arguments.first)
        return NO_NAMES unless memo_class && immutable_elements?(call_node.receiver, scope)
        return NO_NAMES if position.zero? && !memo_stays_the_memo?(block.body, param)

        closed = ClosedBlock.new(block: block, memo: param, memo_class: memo_class,
                                 forbidden: receiver_classes(call_node.receiver, scope), scope: block_scope.call)
        closed.closed? ? [param] : NO_NAMES
      end

      # The name of the block's required parameter at `position`, when it has exactly two plain required ones.
      def positional_parameter(block, position)
        parameters = block.parameters
        return nil unless parameters.is_a?(Prism::BlockParametersNode)

        list = parameters.parameters
        return nil if list.nil? || list.requireds.size != 2 || !list.optionals.empty? || list.rest ||
                      !list.posts.empty?

        param = list.requireds[position]
        param.is_a?(Prism::RequiredParameterNode) ? param.name : nil
      end

      # Whether no two parameters share a name, as `|_, _|` does, where one name is bound to either value.
      def distinct_names?(block)
        names = DeepErasure.parameter_names(block.parameters)
        names.uniq.size == names.size
      end

      def receiver_types(receiver, scope)
        ReceiverAlias.element_sources(receiver).map do |read|
          getter, = MutationWidening::ALIAS_ACCESSORS[read.class]
          getter && scope.public_send(getter, ReceiverAlias.read_name(read))
        end
      end

      def receiver_classes(receiver, scope)
        receiver_types(receiver, scope).flat_map { |type| collection_classes(type) }.uniq
      end

      def collection_classes(type)
        case type
        when Type::Tuple then ["Array"]
        when Type::HashShape then ["Hash"]
        when Type::Nominal then [type.class_name]
        when Type::Constant then [type.value.class.name]
        when Type::Difference then collection_classes(type.base)
        when Type::Union then type.members.flat_map { |member| collection_classes(member) }
        else []
        end
      end

      # Whether the receiver's variables are all bound to core collections whose elements nothing can mutate.
      def immutable_elements?(receiver, scope)
        types = receiver_types(receiver, scope)
        !types.empty? && types.all? { |type| immutable_element_collection?(type) }
      end

      def core_collection?(type)
        case type
        when Type::Tuple, Type::HashShape then true
        when Type::Nominal then CORE_COLLECTIONS.include?(type.class_name)
        when Type::Constant then type.value.nil? || type.value.is_a?(Range) || type.value.is_a?(Set)
        when Type::Difference then core_collection?(type.base)
        when Type::Union then type.members.all? { |member| core_collection?(member) }
        else false
        end
      end

      def immutable_element_collection?(type)
        case type
        when Type::Tuple, Type::HashShape, Type::Nominal then immutable_contents?(type)
        when Type::Constant then type.value.nil?
        when Type::Difference then immutable_element_collection?(type.base)
        when Type::Union then type.members.all? { |member| immutable_element_collection?(member) }
        else false
        end
      end

      def immutable_contents?(type)
        contents = case type
                   when Type::Tuple then type.elements
                   when Type::HashShape then type.pairs.values
                   else CORE_COLLECTIONS.include?(type.class_name) ? type.type_args : []
                   end
        # A nominal with no type argument says nothing about its elements.
        (!contents.empty? || !type.is_a?(Type::Nominal)) &&
          contents.all? { |content| ClosedBlock.immutable_value?(content) }
      end

      # The class of the new, empty object `node` writes (`[]`, `{}`, `""`, `Set.new`), or nil.
      def empty_object_class(node)
        case node
        when Prism::ArrayNode then "Array" if node.elements.empty?
        when Prism::HashNode then "Hash" if node.elements.empty?
        when Prism::StringNode then "String" if node.unescaped.empty?
        when Prism::CallNode then new_class(node)
        end
      end

      def new_class(node)
        return nil unless node.name == :new && node.arguments.nil? && node.block.nil?

        name = top_level_constant(node.receiver)
        name.to_s if NEW_OBJECT_CLASSES.include?(name)
      end

      def top_level_constant(node)
        case node
        when Prism::ConstantReadNode then node.name
        when Prism::ConstantPathNode then node.parent ? nil : node.name
        end
      end

      # Whether every call a mutator reaches the index `name` through takes no block and no argument but an integer
      # literal, so what is mutated is what the index itself answers.
      def plain_chains?(body, name)
        Source::NodeWalker.each(body).all? do |node|
          next true unless DeepErasure.element_mutation_site?(node, [name], nil)

          link = node.receiver
          link = link.receiver while plain_link?(link)
          !link.is_a?(Prism::CallNode) || link.receiver.nil?
        end
      end

      def plain_link?(link)
        return false unless link.is_a?(Prism::CallNode) && link.receiver && link.block.nil?

        (link.arguments&.arguments || []).all? { |argument| argument.is_a?(Prism::IntegerNode) }
      end

      def binds_name?(node, name)
        Source::NodeWalker.each(node).any? { |child| binds_name_node?(child, name) }
      end

      def binds_name_node?(node, name)
        case node
        when Prism::LocalVariableWriteNode, Prism::LocalVariableOperatorWriteNode, Prism::LocalVariableOrWriteNode,
             Prism::LocalVariableAndWriteNode, Prism::LocalVariableTargetNode, Prism::RequiredParameterNode,
             Prism::OptionalParameterNode, Prism::RestParameterNode, Prism::RequiredKeywordParameterNode,
             Prism::OptionalKeywordParameterNode, Prism::KeywordRestParameterNode, Prism::BlockParameterNode,
             Prism::BlockLocalVariableNode
          node.name == name
        else false
        end
      end

      # Whether the block of `inject` / `reduce` answers the memo itself (or a new empty object) on every path, so
      # the next iteration's memo is never an element.
      def memo_stays_the_memo?(body, name)
        memo_valued?(body, name) &&
          Source::NodeWalker.each(body).grep(Prism::NextNode).all? do |node|
            arguments = node.arguments&.arguments
            arguments.nil? || (arguments.size == 1 && memo_valued?(arguments.first, name))
          end
      end

      def memo_valued?(node, name)
        case node
        when nil, Prism::NextNode then true
        when Prism::StatementsNode then memo_valued?(node.body.last, name)
        when Prism::ParenthesesNode then memo_valued?(node.body, name)
        when Prism::ElseNode then memo_valued?(node.statements, name)
        when Prism::IfNode, Prism::UnlessNode then memo_valued_arms?(node, name)
        when Prism::LocalVariableReadNode then node.name == name
        when Prism::CallNode then memo_call_value?(node, name)
        else !empty_object_class(node).nil?
        end
      end

      # A self-returning mutator on the memo answers the memo.
      def memo_call_value?(node, name)
        return !empty_object_class(node).nil? unless ClosedBlock.self_returning?(node.name)

        memo_valued?(node.receiver, name)
      end

      def memo_valued_arms?(node, name)
        other = node.is_a?(Prism::IfNode) ? node.subsequent : node.else_clause
        memo_valued?(node.statements, name) && memo_valued?(other, name)
      end
    end
  end
end
