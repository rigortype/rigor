# frozen_string_literal: true

require "prism"

require_relative "../../source/node_children"
require_relative "../../source/node_walker"
require_relative "../../type"
require_relative "../mutation_widening"
require_relative "../receiver_alias"
require_relative "../set_mutation"

module Rigor
  module Inference
    class StatementEvaluator
      # Issue #4226 — which of a block's parameters can never hold the receiver or one of its elements, so a
      # mutation through one leaves the receiver's literal element type alone. {DeepErasure.widen_element_aliases}
      # otherwise counts every parameter name. Two parameters qualify, on a receiver of a core collection type:
      #
      # - the index of `each_with_index` / `with_index`, an Integer;
      # - the memo of `each_with_object` / `with_object` / `inject` / `reduce`, when every element of the receiver is
      #   of a class nothing mutates (so the memo may hold them and hand them back harmlessly), the memo argument is
      #   a new object (a literal, `Set.new`, `Array.new`, … or a local only ever assigned one and not handed
      #   elsewhere), and neither it nor the block reads the receiver's variable. `inject` / `reduce` must also
      #   answer the memo itself or a new object on every path, which is the next memo.
      #
      # Every doubt keeps the parameter, which widens: a lost literal costs less than a stale one.
      module NonElementParameters
        INDEX_CALLS = %i[each_with_index with_index].freeze
        SECOND_MEMO_CALLS = %i[each_with_object with_object].freeze
        FIRST_MEMO_CALLS = %i[inject reduce].freeze
        CORE_COLLECTIONS = %w[Array Hash Set Range].freeze
        # Mutators that answer their receiver, so a block value built from one is still the memo.
        SELF_RETURNING = %i[<< push append concat unshift prepend insert add merge! update].freeze
        NEW_OBJECT_CLASSES = %i[Array Hash Set String].freeze
        LITERAL_NODES = [
          Prism::ArrayNode, Prism::HashNode, Prism::StringNode, Prism::InterpolatedStringNode, Prism::SymbolNode,
          Prism::IntegerNode, Prism::FloatNode, Prism::NilNode, Prism::TrueNode, Prism::FalseNode,
          Prism::RationalNode, Prism::ImaginaryNode
        ].freeze
        private_constant :INDEX_CALLS, :SECOND_MEMO_CALLS, :FIRST_MEMO_CALLS, :CORE_COLLECTIONS,
                         :SELF_RETURNING, :NEW_OBJECT_CLASSES, :LITERAL_NODES

        private

        # The names of `call_node`'s block parameters that cannot be the receiver or one of its elements.
        def non_element_parameters(call_node, current_scope)
          block = call_node.block
          return NO_REWRITES unless block.is_a?(Prism::BlockNode) && block.body

          name = call_node.name
          if INDEX_CALLS.include?(name)
            index_parameter(call_node, block, current_scope)
          elsif SECOND_MEMO_CALLS.include?(name)
            memo_parameter(call_node, block, current_scope, position: 1)
          elsif FIRST_MEMO_CALLS.include?(name)
            memo_parameter(call_node, block, current_scope, position: 0)
          else
            NO_REWRITES
          end
        end

        def index_parameter(call_node, block, current_scope)
          param = positional_parameter(block, 1)
          return NO_REWRITES unless param && core_receiver?(call_node.receiver, current_scope)

          rebound = each_memo_name_node(block.body, param).any? { |node, _| !node.is_a?(Prism::LocalVariableReadNode) }
          rebound ? NO_REWRITES : [param]
        end

        def memo_parameter(call_node, block, current_scope, position:)
          param = positional_parameter(block, position)
          arguments = call_node.arguments&.arguments
          return NO_REWRITES unless param && arguments&.size == 1 &&
                                    immutable_elements?(call_node.receiver, current_scope)

          memo = arguments.first
          receivers = receiver_names(call_node.receiver)
          return NO_REWRITES if reads_any?(memo, receivers) && !memo.is_a?(Prism::LocalVariableReadNode)
          return NO_REWRITES if reads_any?(block.body, receivers)
          return NO_REWRITES unless new_memo?(memo, call_node, current_scope)
          return NO_REWRITES if position.zero? && !memo_stays_the_memo?(block.body, param)

          [param]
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

        def core_receiver?(receiver, current_scope)
          receiver_types(receiver, current_scope).all? { |type| core_collection?(type) }
        end

        # Whether the receiver's variables are all bound to core collections whose elements nothing can mutate.
        def immutable_elements?(receiver, current_scope)
          types = receiver_types(receiver, current_scope)
          !types.empty? && types.all? { |type| immutable_element_collection?(type) }
        end

        def receiver_types(receiver, current_scope)
          ReceiverAlias.element_sources(receiver).map do |read|
            getter, = MutationWidening::ALIAS_ACCESSORS[read.class]
            getter && current_scope.public_send(getter, ReceiverAlias.read_name(read))
          end
        end

        def receiver_names(receiver)
          ReceiverAlias.element_sources(receiver).map { |read| ReceiverAlias.read_name(read) }
        end

        def reads_any?(node, names)
          Source::NodeWalker.each(node).any? do |child|
            ReceiverAlias::LOCAL_OR_IVAR_READS.include?(child.class) && names.include?(child.name)
          end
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
          when Type::Tuple then type.elements.all? { |element| memo_immutable_value?(element) }
          when Type::HashShape then type.pairs.values.all? { |value| memo_immutable_value?(value) }
          when Type::Nominal
            CORE_COLLECTIONS.include?(type.class_name) && !type.type_args.empty? &&
              type.type_args.all? { |arg| memo_immutable_value?(arg) }
          when Type::Constant then type.value.nil?
          when Type::Difference then immutable_element_collection?(type.base)
          when Type::Union then type.members.all? { |member| immutable_element_collection?(member) }
          else false
          end
        end

        # Whether the memo argument is an object no other variable holds: a new one, or a local that only ever holds
        # a new one and is not the receiver.
        def new_memo?(node, call_node, current_scope)
          return true if new_object?(node)
          return false unless node.is_a?(Prism::LocalVariableReadNode)

          !receiver_names(call_node.receiver).include?(node.name) &&
            private_local?(node, call_node, current_scope.match_frame)
        end

        def new_object?(node)
          return true if LITERAL_NODES.include?(node.class)
          return false unless node.is_a?(Prism::CallNode)
          return node.receiver.is_a?(Prism::StringNode) if %i[+@ dup].include?(node.name)

          node.name == :new && top_level_constant?(node.receiver, NEW_OBJECT_CLASSES)
        end

        def top_level_constant?(node, names)
          case node
          when Prism::ConstantReadNode then names.include?(node.name)
          when Prism::ConstantPathNode then node.parent.nil? && names.include?(node.name)
          else false
          end
        end

        # Whether every write of the local `read` reads stores a new object, and nothing hands that object on before
        # the call: before it, each read is the receiver of a call that keeps it, and after it, no loop or block
        # around the call can run the read again first.
        def private_local?(read, call_node, frame)
          body = frame&.body
          return false if body.nil? || (frame.parameters && binds_name?(frame.parameters, read.name))

          written = false
          repeats = false
          after = []
          Source::NodeWalker.each_with_ancestors(body) do |node, ancestors|
            if node.equal?(call_node)
              repeats = ancestors.any? { |ancestor| repeating?(ancestor) }
            elsif dynamic_binding_call?(node)
              return false
            elsif binds_name_node?(node, read.name)
              return false unless node.is_a?(Prism::LocalVariableWriteNode) && new_object?(node.value)

              written = true
            elsif node.is_a?(Prism::LocalVariableReadNode) && node.name == read.name && !node.equal?(read) &&
                  !confined_read?(node, ancestors)
              return false if node.location.start_offset < call_node.location.end_offset

              after << node
            end
          end
          written && (after.empty? || !repeats)
        end

        def repeating?(node)
          node.is_a?(Prism::BlockNode) || node.is_a?(Prism::LambdaNode) || node.is_a?(Prism::WhileNode) ||
            node.is_a?(Prism::UntilNode) || node.is_a?(Prism::ForNode)
        end

        def dynamic_binding_call?(node)
          node.is_a?(Prism::CallNode) && node.receiver.nil? && %i[binding eval].include?(node.name)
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

        # `[node, ancestors]` for every read or write of the local `name` in the block's own scope.
        def each_memo_name_node(body, name)
          return enum_for(:each_memo_name_node, body, name) unless block_given?

          Source::NodeWalker.each_with_ancestors(body) do |node, ancestors|
            next unless MEMO_NAME_NODES.any? { |klass| node.is_a?(klass) } && node.name == name
            next unless node.depth == scope_nesting(ancestors)

            yield [node, ancestors.dup]
          end
        end

        # Whether the read of a memo local hands its object to no other holder: the receiver of a store whose value is
        # dropped, or a bare statement whose value is dropped.
        def confined_read?(read, ancestors)
          parent = ancestors.last
          unless parent.respond_to?(:receiver) && parent.receiver.equal?(read)
            return memo_value_discarded?(read, ancestors)
          end

          parent.is_a?(Prism::CallNode) && parent.block.nil? &&
            (CONTENT_MUTATORS.include?(parent.name) || SetMutation::MUTATORS.include?(parent.name)) &&
            memo_value_discarded?(parent, ancestors[0...-1])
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
          when nil then true
          when Prism::StatementsNode then memo_valued?(node.body.last, name)
          when Prism::ParenthesesNode then memo_valued?(node.body, name)
          when Prism::ElseNode then memo_valued?(node.statements, name)
          when Prism::IfNode then memo_valued?(node.statements, name) && memo_valued?(node.subsequent, name)
          when Prism::UnlessNode then memo_valued?(node.statements, name) && memo_valued?(node.else_clause, name)
          when Prism::LocalVariableReadNode then node.name == name
          when Prism::NextNode then true
          when Prism::CallNode
            (SELF_RETURNING.include?(node.name) && memo_valued?(node.receiver, name)) || new_object?(node)
          else new_object?(node)
          end
        end
      end
    end
  end
end
