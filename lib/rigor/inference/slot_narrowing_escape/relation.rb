# frozen_string_literal: true

require "prism"

require_relative "../../memo_audit"
require_relative "../../typing_state"
require_relative "../../source/node_children"

module Rigor
  module Inference
    module SlotNarrowingEscape
      # Which variables of a body may hold parts of one another, read off the syntax alone: a variable is tied to each
      # one its value mentions, a receiver to each one an argument mentions, and a block parameter to both. The tie is
      # symmetric and transitive, and a name is one variable in every block.
      class Relation
        MEMO = TypingState.memo(
          :slot_doubt_relations,
          run_scoped: true, audit: "slot doubt relation",
          reason: "keyed by the body node; the relation is a pure function of the body"
        )
        private_constant :MEMO

        VARIABLES = Set[
          Prism::LocalVariableReadNode, Prism::LocalVariableWriteNode, Prism::LocalVariableTargetNode,
          Prism::LocalVariableOrWriteNode, Prism::LocalVariableAndWriteNode, Prism::LocalVariableOperatorWriteNode,
          Prism::InstanceVariableReadNode, Prism::InstanceVariableWriteNode, Prism::InstanceVariableTargetNode,
          Prism::InstanceVariableOrWriteNode, Prism::InstanceVariableAndWriteNode,
          Prism::InstanceVariableOperatorWriteNode, Prism::GlobalVariableReadNode, Prism::GlobalVariableWriteNode,
          Prism::ClassVariableReadNode, Prism::ClassVariableWriteNode, Prism::GlobalVariableOrWriteNode,
          Prism::ClassVariableOrWriteNode, Prism::RequiredParameterNode, Prism::OptionalParameterNode,
          Prism::RestParameterNode, Prism::RequiredKeywordParameterNode, Prism::OptionalKeywordParameterNode
        ].freeze
        # The nodes whose every variable is tied: a binding holds its target and its value, a call its receiver, its
        # arguments and its block's parameters.
        TIES = Set[Prism::MultiWriteNode, Prism::MatchPredicateNode, Prism::MatchRequiredNode].freeze
        UNNAMING = Set[Prism::DefNode, Prism::InterpolatedStringNode].freeze
        NONE = [].freeze
        # An operator that keeps nothing of its argument: each one but `<<` and `[]=`.
        KEEPS_NOTHING = /\A(?!<<\z|\[\]=\z)[^[:word:]]/
        private_constant :VARIABLES, :TIES, :UNNAMING, :NONE, :KEEPS_NOTHING

        def self.of(scope)
          body = scope.match_frame&.body
          return new(nil) if body.nil?
          return new(body) if MemoAudit.enabled? && MemoAudit.suspended?

          table = TypingState.current.weak_key_map(MEMO)
          relation = table[body]
          return table[body] = MemoAudit.key_audit("slot doubt relation") { new(body) } if relation.nil?

          MemoAudit.check("slot doubt relation", relation.groups, body) { new(body).groups } if MemoAudit.enabled?
          relation
        end

        # Each variable that is tied to another, with one that stands for its group.
        attr_reader :groups

        def initialize(body)
          @parents = {}
          @names = {}.compare_by_identity
          tie_all(body) if body
          @groups = @parents.keys.to_h { |name| [name, find(name)] }.freeze
          @rooted = @groups.filter_map { |name, group| group if name.start_with?("@", "$") }.to_set
        end

        # Whether `node` mentions `name` or a variable tied to it, outside each part the block answers true for.
        def mentions?(node, name, &)
          group = group_of(name)
          names(node).any? { |other| group_of(other) == group } && mentioned?(node, group, &)
        end

        # Whether `name` is tied to a variable that code outside the body reads too.
        def rooted?(name) = name.start_with?("@") || @rooted.include?(group_of(name))

        private

        def group_of(name) = @groups.fetch(name, name)

        def mentioned?(node, group, &left_out)
          return false if names(node).empty? || left_out.call(node)

          own = own_name(node)
          return true if own && group_of(own) == group

          node.rigor_each_child { |child| return true if mentioned?(child, group, &left_out) }
          false
        end

        def find(name)
          parent = @parents[name]
          return name if parent.nil? || parent == name

          @parents[name] = find(parent)
        end

        def tie(names)
          first, *rest = names
          return if first.nil?

          root = find(first)
          @parents[first] ||= root
          rest.each { |name| @parents[find(name)] = root }
        end

        # Each variable `node` mentions, in blocks too. An interpolated string is a new object that holds none of them.
        def names(node)
          return NONE if node.nil? || UNNAMING.include?(node.class)

          @names[node] ||= begin
            own = own_name(node)
            found = nil
            node.rigor_each_child do |child|
              below = names(child)
              found = found.nil? ? below : found | below unless below.empty?
            end
            own ? [own] | (found || NONE) : found || NONE
          end
        end

        def own_name(node)
          return :it if node.instance_of?(Prism::ItLocalVariableReadNode)

          node.name if VARIABLES.include?(node.class)
        end

        def tie_all(node)
          return if node.instance_of?(Prism::DefNode)

          tie_node(node)
          node.rigor_each_child { |child| tie_all(child) }
        end

        def tie_node(node)
          case node
          when Prism::CallNode then tie_call(node)
          when Prism::ForNode then tie(names(node.index) | names(node.collection))
          when Prism::CaseMatchNode
            tie(names(node.predicate) | node.conditions.flat_map { |clause| names(clause.pattern) })
          when Prism::IndexOrWriteNode, Prism::IndexAndWriteNode, Prism::IndexOperatorWriteNode,
               Prism::CallOrWriteNode, Prism::CallAndWriteNode
            tie(names(node.receiver) | names(node.value))
          else
            tie(names(node)) if TIES.include?(node.class) || binding?(node)
          end
        end

        def binding?(node) = VARIABLES.include?(node.class) && node.respond_to?(:value)

        def tie_call(node)
          operator = KEEPS_NOTHING.match?(node.name)
          held = names(node.receiver)
          held |= names(node.arguments) unless operator || held.empty?
          tie(held) unless operator
          block = node.block
          return unless block.instance_of?(Prism::BlockNode)

          tie(held | names(node.arguments) | parameters(block))
        end

        def parameters(block)
          case block.parameters
          when Prism::ItParametersNode then [:it]
          when Prism::NumberedParametersNode then (1..block.parameters.maximum).map { |index| :"_#{index}" }
          else names(block.parameters)
          end
        end
      end
      private_constant :Relation
    end
  end
end
