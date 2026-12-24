# frozen_string_literal: true

require "prism"

require_relative "../../source/node_walker"
require_relative "../set_mutation"

module Rigor
  module Inference
    class StatementEvaluator
      # Issue #4226 — whether a local passed as a block call's memo holds an object no other variable reaches, so
      # the memo parameter cannot be the receiver ({NonElementParameters}). Syntactic and frame-wide, never an alias
      # analysis: every doubt answers false.
      module PrivateLocalMemo
        private

        # Whether every write of the local `read` reads stores a new object, and nothing hands that object on before
        # the call: before it, each read is the receiver of a call that keeps it, and after it, no loop or block
        # around the call can run the read again first.
        def private_local?(read, call_node, frame)
          return false unless frame_local?(read, frame)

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

        # A method parameter may come in holding any object.
        def frame_local?(read, frame)
          !frame&.body.nil? && !(frame.parameters && binds_name?(frame.parameters, read.name))
        end

        # What `node` does to the local `read` reads: `:new_write` stores a new object in it, `:hand_on` is a read
        # that may give its object to another holder, `:other` is any other write or an `eval`, else nil.
        def local_use(node, read, ancestors)
          return :other if dynamic_binding_call?(node)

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
      end
    end
  end
end
