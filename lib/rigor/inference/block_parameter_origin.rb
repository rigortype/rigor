# frozen_string_literal: true

require "prism"

require_relative "../source/node_walker"
require_relative "../type"
require_relative "content_join"
require_relative "mutation_widening"
require_relative "receiver_alias"
require_relative "set_mutation"
require_relative "string_mutation"

module Rigor
  module Inference
    # Issue #4226 — which of a block's parameters can never hold the receiver or one of its elements, so a mutation
    # through one leaves the receiver's literal element type alone. {DeepErasure.widen_element_aliases} otherwise
    # counts every parameter name. Two parameters qualify, on a receiver of a core collection type:
    #
    # - the index of `each_with_index` / `with_index`, an Integer;
    # - the memo of `each_with_object` / `with_object` / `inject` / `reduce`, when every element of the receiver is
    #   of a class nothing mutates (so the memo may hold them and hand them back harmlessly), the memo argument is a
    #   new object (a literal, `Set.new`, `Array.new`, … or a local only ever assigned one and not handed elsewhere),
    #   and neither it nor the block reads the receiver's variable. `inject` / `reduce` must also answer the memo
    #   itself or a new object on every path, which is the next memo.
    #
    # Syntactic, never an alias analysis: every doubt keeps the parameter, which widens, since a lost literal costs
    # less than a stale one.
    module BlockParameterOrigin
      NO_NAMES = [].freeze
      INDEX_CALLS = %i[each_with_index with_index].freeze
      SECOND_MEMO_CALLS = %i[each_with_object with_object].freeze
      FIRST_MEMO_CALLS = %i[inject reduce].freeze
      CORE_COLLECTIONS = %w[Array Hash Set Range].freeze
      IMMUTABLE_CLASSES = %w[Integer Float Symbol NilClass TrueClass FalseClass Rational Complex].freeze
      # Mutators that answer their receiver, so a block value built from one is still the memo.
      SELF_RETURNING = %i[<< push append concat unshift prepend insert add merge! update].freeze
      STORES = (ContentJoin::CONTENT_ADDERS | StringMutation::MUTATORS | SetMutation::MUTATORS).freeze
      NEW_OBJECT_CLASSES = %i[Array Hash Set String].freeze
      LITERAL_NODES = [Prism::ArrayNode, Prism::HashNode, Prism::StringNode, Prism::InterpolatedStringNode,
                       Prism::SymbolNode, Prism::IntegerNode, Prism::FloatNode, Prism::NilNode, Prism::TrueNode,
                       Prism::FalseNode, Prism::RationalNode, Prism::ImaginaryNode].freeze
      private_constant :NO_NAMES, :INDEX_CALLS, :SECOND_MEMO_CALLS, :FIRST_MEMO_CALLS, :CORE_COLLECTIONS,
                       :IMMUTABLE_CLASSES, :SELF_RETURNING, :STORES, :NEW_OBJECT_CLASSES, :LITERAL_NODES

      module_function

      # The names of `call_node`'s block parameters that cannot be the receiver or one of its elements, `scope` being
      # the one whose bindings the widening rewrites.
      def non_elements(call_node, scope)
        block = call_node.block
        return NO_NAMES unless block.is_a?(Prism::BlockNode) && block.body

        name = call_node.name
        if INDEX_CALLS.include?(name)
          index_parameter(call_node, block, scope)
        elsif SECOND_MEMO_CALLS.include?(name)
          memo_parameter(call_node, block, scope, position: 1)
        elsif FIRST_MEMO_CALLS.include?(name)
          memo_parameter(call_node, block, scope, position: 0)
        else
          NO_NAMES
        end
      end

      def index_parameter(call_node, block, scope)
        param = positional_parameter(block, 1)
        return NO_NAMES unless param && receiver_types(call_node.receiver, scope).all? { |t| core_collection?(t) }

        binds_name?(block.body, param) ? NO_NAMES : [param]
      end

      def memo_parameter(call_node, block, scope, position:)
        param = positional_parameter(block, position)
        arguments = call_node.arguments&.arguments
        return NO_NAMES unless param && arguments&.size == 1 && immutable_elements?(call_node.receiver, scope)
        return NO_NAMES unless apart_from_receiver?(arguments.first, call_node, block, scope)
        return NO_NAMES if position.zero? && !memo_stays_the_memo?(block.body, param)

        [param]
      end

      # Whether the memo argument is an object the receiver is not: neither it nor the block reads a variable that
      # may hold the receiver, and it is new, or a local that only ever holds a new one.
      def apart_from_receiver?(memo, call_node, block, scope)
        holders = receiver_holders(call_node.receiver, scope)
        return false if reads_any?(block.body, holders)
        return private_local?(memo, call_node, scope.match_frame) if memo.is_a?(Prism::LocalVariableReadNode)

        new_object?(memo) && !reads_any?(memo, holders)
      end

      # The receiver's variables, and every other local or instance variable bound to the same type, which may be
      # an alias of one (`a = @ops`).
      def receiver_holders(receiver, scope)
        names = ReceiverAlias.element_sources(receiver).map { |read| ReceiverAlias.read_name(read) }
        types = receiver_types(receiver, scope)
        names + [*scope.locals, *scope.ivars].filter_map { |name, type| name if types.include?(type) }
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

      def receiver_types(receiver, scope)
        ReceiverAlias.element_sources(receiver).map do |read|
          getter, = MutationWidening::ALIAS_ACCESSORS[read.class]
          getter && scope.public_send(getter, ReceiverAlias.read_name(read))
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
        (!contents.empty? || !type.is_a?(Type::Nominal)) && contents.all? { |content| immutable_value?(content) }
      end

      def immutable_value?(type)
        case type
        when Type::Union then type.members.all? { |member| immutable_value?(member) }
        when Type::Constant then IMMUTABLE_CLASSES.include?(type.value.class.name)
        when Type::Nominal then IMMUTABLE_CLASSES.include?(type.class_name)
        when Type::IntegerRange, Type::FloatRange then true
        else false
        end
      end

      def new_object?(node)
        return true if LITERAL_NODES.include?(node.class)
        return false unless node.is_a?(Prism::CallNode)
        return node.receiver.is_a?(Prism::StringNode) if %i[+@ dup].include?(node.name)

        node.name == :new && NEW_OBJECT_CLASSES.include?(top_level_constant(node.receiver))
      end

      def top_level_constant(node)
        case node
        when Prism::ConstantReadNode then node.name
        when Prism::ConstantPathNode then node.parent ? nil : node.name
        end
      end

      def reads_any?(node, names)
        Source::NodeWalker.each(node).any? do |child|
          ReceiverAlias::LOCAL_OR_IVAR_READS.include?(child.class) && names.include?(child.name)
        end
      end

      # Whether every write of the local `read` reads stores a new object, and nothing hands that object on before
      # the call: before it, each read is the receiver of a call that keeps it, and after it, no loop or block
      # around the call can run the read again first.
      def private_local?(read, call_node, frame)
        return false if seeded?(read, frame)

        written = handed_on = repeats = false
        Source::NodeWalker.each_with_ancestors(frame.body) do |node, ancestors|
          next repeats = ancestors.any? { |ancestor| repeating?(ancestor) } if node.equal?(call_node)

          case local_use(node, read, ancestors)
          when :new_write then written = true
          when :other then return false
          when :hand_on
            return false if node.location.start_offset < call_node.location.end_offset

            handed_on = true
          end
        end
        written && !(handed_on && repeats)
      end

      # Whether the local may hold an object before any write: a method parameter, or a frame this cannot walk.
      def seeded?(read, frame) = frame&.body.nil? || (frame.parameters && binds_name?(frame.parameters, read.name))

      # What `node` does to the local `read` reads: `:new_write` stores a new object in it, `:hand_on` is a read
      # that may give its object to another holder, `:other` is any other write or an `eval`, else nil.
      def local_use(node, read, ancestors)
        return :other if node.is_a?(Prism::CallNode) && node.receiver.nil? && %i[binding eval].include?(node.name)

        if binds_name_node?(node, read.name)
          return node.is_a?(Prism::LocalVariableWriteNode) && new_object?(node.value) ? :new_write : :other
        end
        return nil unless node.is_a?(Prism::LocalVariableReadNode) && node.name == read.name && !node.equal?(read)

        :hand_on unless confined_read?(node, ancestors)
      end

      def repeating?(node)
        node.is_a?(Prism::BlockNode) || node.is_a?(Prism::LambdaNode) || node.is_a?(Prism::WhileNode) ||
          node.is_a?(Prism::UntilNode) || node.is_a?(Prism::ForNode)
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

      # Whether the read of a memo local hands its object to no other holder: a statement whose value is dropped, or
      # the receiver of a store that is one.
      def confined_read?(read, ancestors)
        parent = ancestors.last
        return dropped_statement?(read, parent) unless parent.respond_to?(:receiver) && parent.receiver.equal?(read)

        parent.is_a?(Prism::CallNode) && parent.block.nil? && STORES.include?(parent.name) &&
          dropped_statement?(parent, ancestors[-2])
      end

      def dropped_statement?(node, parent)
        parent.is_a?(Prism::StatementsNode) && !parent.body.last.equal?(node)
      end

      # Whether the block of `inject` / `reduce` answers the memo itself (or a new object) on every path, so the next
      # iteration's memo is never an element.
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
        when Prism::CallNode
          (SELF_RETURNING.include?(node.name) && memo_valued?(node.receiver, name)) || new_object?(node)
        else new_object?(node)
        end
      end

      def memo_valued_arms?(node, name)
        other = node.is_a?(Prism::IfNode) ? node.subsequent : node.else_clause
        memo_valued?(node.statements, name) && memo_valued?(other, name)
      end
    end
  end
end
