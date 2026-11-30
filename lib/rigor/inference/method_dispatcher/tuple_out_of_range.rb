# frozen_string_literal: true

require "prism"

require_relative "../../type"

module Rigor
  module Inference
    module MethodDispatcher
      # Issue #3333 — an out-of-range `[]` / `at` / one-argument `slice` with a `Constant[Integer]` on a Tuple, which
      # Ruby answers with nil (`fetch` raises and is not one). {ShapeDispatch} asks {.index_read?} first and returns
      # {.answer}: the projection's every-element union plus `nil` (the maintainer's ruling, 2026-11-30), only when the
      # read's receiver is vouched fresh ({.fresh_receiver?}). A Tuple carrier can be stale: an object a global, an
      # instance variable or a parameter holds may have grown where no census looks, and an added `nil` there reports
      # `possible-nil-receiver` on correct code. So the rule is an allowlist and fails open: every other receiver, and
      # an empty Tuple, whose projection names no element, declines to the projection's nil-free answer.
      module TupleOutOfRange
        READS = Set[:[], :slice, :at].freeze
        # The bindings of a local other than a plain write: none of them is vouched.
        OTHER_BINDINGS = [
          Prism::LocalVariableOperatorWriteNode, Prism::LocalVariableOrWriteNode, Prism::LocalVariableAndWriteNode,
          Prism::LocalVariableTargetNode, Prism::RequiredParameterNode, Prism::OptionalParameterNode,
          Prism::RestParameterNode, Prism::RequiredKeywordParameterNode, Prism::OptionalKeywordParameterNode,
          Prism::KeywordRestParameterNode, Prism::BlockParameterNode, Prism::BlockLocalVariableNode
        ].freeze
        # The bodies that open a new local scope, so a write in them binds another local.
        SCOPE_GATES = [Prism::DefNode, Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode].freeze
        # The calls a vouched local may be the receiver of: reads that neither return nor yield the receiver itself
        # (`each`, `tap`, `itself`, `to_a` and `freeze` do, and the census follows no alias they make), beside the
        # mutators, after which the census no longer leaves a Tuple.
        RECEIVER_READS = Set[
          :[], :at, :slice, :fetch, :dig, :values_at, :first, :last, :take, :drop, :size, :length, :count, :empty?,
          :any?, :all?, :none?, :one?, :include?, :index, :find_index, :find, :detect, :map, :collect, :flat_map,
          :filter_map, :select, :filter, :reject, :partition, :group_by, :tally, :sum, :min, :max, :minmax, :min_by,
          :max_by, :sort, :sort_by, :reverse, :rotate, :uniq, :compact, :flatten, :zip, :product, :join, :reduce,
          :inject, :each_slice, :each_cons, :sample, :shuffle, :dup, :clone, :to_s, :inspect, :hash, :==, :!=, :eql?,
          :<=>, :+, :-, :*, :&, :|, :frozen?, :nil?, :is_a?, :kind_of?, :instance_of?, :respond_to?, :class
        ].freeze
        # `self` in a top-level `def`; outside any `def` the file body's scope has none.
        TOP_SELF = Type::Combinator.nominal_of("Object")
        private_constant :READS, :OTHER_BINDINGS, :SCOPE_GATES, :RECEIVER_READS, :TOP_SELF

        module_function

        def index_read?(receiver, method_name, args)
          return false unless receiver.is_a?(Type::Tuple) && READS.include?(method_name) && args.size == 1

          index = args.first
          return false unless index.is_a?(Type::Constant) && index.value.is_a?(Integer)

          size = receiver.elements.size
          index.value >= size || index.value < -size
        end

        # The read's answer, or nil to defer.
        def answer(tuple, call_node, scope)
          return nil if tuple.elements.empty?
          return nil unless call_node.respond_to?(:receiver) && fresh_receiver?(call_node.receiver, scope)

          Type::Combinator.union(*tuple.elements, Type::Combinator.constant_of(nil))
        end

        # Vouched fresh: an Array literal; a call to a project method whose every return is an Array literal
        # ({.fresh_call?}); or a local whose every write in its frame is one of those, and which nothing in the frame
        # hands to a `Method` / `UnboundMethod` ({.fresh_local?}). The Tuple carrier itself says the mutation census
        # left the local unmutated.
        def fresh_receiver?(node, scope)
          case node
          when Prism::ArrayNode then true
          when Prism::CallNode then fresh_call?(node, scope)
          when Prism::LocalVariableReadNode then fresh_local?(node.name, scope)
          else false
          end
        end

        def fresh_value?(node, scope)
          node.is_a?(Prism::ArrayNode) || (node.is_a?(Prism::CallNode) && fresh_call?(node, scope))
        end

        # A receiverless (or `self.`) call to the one project `def` of that name ({.sole_def}), whose every return is an
        # Array literal: it builds a new array on each call. A core or RBS method
        # (`dup`, `to_a`, `itself`) is never one.
        def fresh_call?(call_node, scope)
          return false if scope.nil? || !(call_node.receiver.nil? || call_node.receiver.is_a?(Prism::SelfNode))
          return false unless call_node.block.nil?

          def_node = sole_def(call_node.name, scope)
          !def_node.nil? && literal_returns?(def_node)
        end

        # The def a receiverless call names when it is the project's only instance-side def of that name: at the top
        # level with no class defining it, or on `self`'s class with no top-level def, and not open to an override
        # (a module owner, or a class a project class inherits from).
        def sole_def(name, scope)
          owners = scope.user_instance_def_owners(name)
          self_type = scope.self_type
          return (scope.top_level_def_for(name) if owners.empty?) if self_type.nil? || self_type == TOP_SELF
          return nil unless self_type.is_a?(Type::Nominal) && owners == [[self_type.class_name, false]]

          scope.user_def_for(self_type.class_name, name) if scope.top_level_def_for(name).nil?
        end

        # Every value the method returns is an Array literal: its body's value, and each `return`'s.
        def literal_returns?(def_node)
          body = def_node.body
          return false if body.nil? || body.is_a?(Prism::BeginNode)

          literal_value?(body) && returns_literal?(body)
        end

        def literal_value?(node)
          case node
          when Prism::ArrayNode, Prism::ReturnNode then true
          when Prism::StatementsNode then !node.body.empty? && literal_value?(node.body.last)
          when Prism::ParenthesesNode then !node.body.nil? && literal_value?(node.body)
          when Prism::IfNode then literal_value?(node.statements) && literal_value?(node.subsequent)
          when Prism::ElseNode then literal_value?(node.statements)
          else false
          end
        end

        # Each `return` under `node`, outside a nested `def` or lambda, returns one Array literal.
        def returns_literal?(node)
          return true if node.is_a?(Prism::DefNode) || node.is_a?(Prism::LambdaNode)

          if node.is_a?(Prism::ReturnNode)
            arguments = node.arguments&.arguments
            return false unless arguments&.size == 1 && arguments.first.is_a?(Prism::ArrayNode)
          end
          node.compact_child_nodes.all? { |child| returns_literal?(child) }
        end

        # Every binding of `name` in the frame the read runs in is a write of a fresh value, and every read of it is the
        # receiver of a {RECEIVER_READS} name, a mutator or an index write: an argument, an element, a hash value, an
        # assignment's value, a `bind_call` operand, the receiver of `method`, `each` or `tap` hands the object to a
        # holder the census may not follow. A parameter of that name, any other binding (`||=`, a block parameter, a
        # multiple-assignment target) and a scope without a frame are not vouched.
        def fresh_local?(name, scope)
          frame = scope&.match_frame
          return false if frame.nil?
          return false if frame.parameters && bindings_fail?(frame.parameters, name, scope)

          !bindings_fail?(frame.body, name, scope)
        end

        # `receiver_position` is true when `node` is the receiver of the node above it.
        def bindings_fail?(node, name, scope, receiver_position: false)
          return false if node.nil? || SCOPE_GATES.any? { |gate| node.is_a?(gate) }
          return true if binding_fails?(node, name, scope, receiver_position)

          receiver = node.receiver if node.respond_to?(:receiver)
          node.compact_child_nodes.any? do |child|
            bindings_fail?(child, name, scope, receiver_position: child.equal?(receiver) && contained_receiver?(node))
          end
        end

        def contained_receiver?(node)
          return true unless node.is_a?(Prism::CallNode)

          RECEIVER_READS.include?(node.name) || MutationWidening::SHAPE_MUTATORS.include?(node.name)
        end

        def binding_fails?(node, name, scope, receiver_position)
          case node
          when Prism::LocalVariableWriteNode then node.name == name && !fresh_value?(node.value, scope)
          when Prism::LocalVariableReadNode then node.name == name && !receiver_position
          when *OTHER_BINDINGS then node.name == name
          else false
          end
        end
      end
    end
  end
end
