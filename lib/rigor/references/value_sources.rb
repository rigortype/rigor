# frozen_string_literal: true

require "prism"

require_relative "receiver_classes"
require_relative "local_sources"

module Rigor
  module References
    # ADR-136 WD3 — where a call's receiver may get its value, for `site.lower-bound-receiver`. The receiver's type is
    # typed from what the engine reads, which is the ancestor's definition of every method that produced it; a project
    # descendant, includer or extender may answer one of those methods first, or write the instance variable, and
    # hand back another class.
    #
    # {#risky?} walks the receiver expression whole (parentheses, `begin`, the rescue modifier, `if` and the ternary,
    # `&&` and `||`, a call's receiver, arguments and block) and follows each local to every write of it in its local
    # scope ({LocalSources}). The value may come from `self` where the walk meets a receiverless or `self.` call (a
    # `send`, `public_send`, `__send__` or `method(...)` on `self` included) or an instance variable read. Such a
    # value is risky wherever `self`'s class or module has a project descendant, includer or extender that defines any
    # method or writes any instance variable ({ReceiverReads#self_open?}; the coarse rule of the review of #3697,
    # aligned with #3701), and an instance variable is risky wherever code anywhere in the corpus may write its name
    # on another object ({ReverseAncestry#ivar_unknown?}). A call on another receiver is risky where a lookup from a
    # project descendant of its class may answer it first, or, where the receiver is untyped, where the project
    # defines its name anywhere; and a read no write can be followed to (a class or global variable, `yield`) is
    # risky.
    class ValueSources
      # Where a value expression is read: the node holding its locals (a `def`, a class or module body, or the
      # program), the sides `self` may be there (nil when unknown), and the scope index typing its nodes.
      Frame = Data.define(:root, :sides, :index, :scope)

      # Reads no write can be followed to.
      UNKNOWN_READS = [
        Prism::ClassVariableReadNode, Prism::GlobalVariableReadNode, Prism::YieldNode, Prism::BackReferenceReadNode,
        Prism::NumberedReferenceReadNode
      ].freeze

      # @param reads — the {ReceiverReads} that answers whether `self` is open and whether a project descendant
      #   answers a call first.
      def initialize(reads:, scope:, ancestry:)
        @reads = reads
        @scope = scope
        @ancestry = ancestry
        @locals = {}.compare_by_identity
      end

      # Whether some value `node`, read in `frame`, may hold comes from `self` where it is open, from a call some
      # project descendant may answer first, or from a read no write can be followed to.
      def risky?(node, frame)
        seen = Set.new
        work = [node]
        until work.empty?
          return true if expression_risky?(work.pop, frame, seen, work)
        end
        false
      end

      private

      # The scope gate is a guard: a value expression holds no `def` or body whose value it takes.
      # A `def` is its name as a Symbol, whatever its body reads.
      def expression_risky?(root, frame, seen, work)
        return false if root.is_a?(Prism::DefNode)

        stack = [root]
        until stack.empty?
          node = stack.pop
          next if !node.equal?(root) && LocalSources::SCOPE_GATES.any? { |gate| node.is_a?(gate) }
          return true if node_risky?(node, frame, seen, work)

          stack.concat(node.compact_child_nodes)
        end
        false
      end

      def node_risky?(node, frame, seen, work)
        case node
        when Prism::CallNode then call_risky?(node, frame)
        when Prism::LocalVariableReadNode, Prism::ItLocalVariableReadNode
          local_risky?(node.is_a?(Prism::LocalVariableReadNode) ? node.name : :it, frame, seen, work)
        when Prism::InstanceVariableReadNode
          @ancestry.ivar_unknown?(node.name) || @reads.self_open?(frame.sides)
        when Prism::SelfNode then @reads.self_open?(frame.sides)
        when *UNKNOWN_READS then true
        else false
        end
      end

      def call_risky?(call, frame)
        receiver = call.receiver
        return false if receiver.is_a?(Prism::ConstantReadNode) || receiver.is_a?(Prism::ConstantPathNode)

        self_call = receiver.nil? || receiver.is_a?(Prism::SelfNode)
        return true if self_call && @reads.self_open?(frame.sides)

        sides = self_call ? frame.sides : typed_sides(receiver, frame)
        return @scope.project_method_name?(call.name) unless sides.is_a?(Array)

        sides.any? { |owner, side| @reads.overridden_below?(owner, side, call.name) }
      end

      def typed_sides(receiver, frame)
        type = (frame.index[receiver] || frame.scope).type_of(receiver)
        sides = type && ReceiverClasses.of(type)
        sides.is_a?(Array) ? sides : nil
      end

      # Queues the sources of a local; true where no write of it can be followed. That branch is a guard: Prism reads a
      # name as a local only where its scope writes it or takes it as a parameter.
      def local_risky?(name, frame, seen, work)
        return false unless seen.add?([:local, frame.root.object_id, name])

        sources = (@locals[frame.root] ||= LocalSources.collect(frame.root))[name]
        return true if sources.nil? || sources.empty?

        sources.each { |source| work << source unless source == LocalSources::SAFE }
        false
      end
    end
  end
end
