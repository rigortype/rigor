# frozen_string_literal: true

require "prism"

require_relative "receiver_classes"
require_relative "local_sources"
require_relative "ivar_writes"

module Rigor
  module References
    # ADR-136 WD3 — where a call's receiver may get its value, for `site.lower-bound-receiver`. The receiver's type is
    # typed from what the engine reads, which is the ancestor's definition of every method that produced it; a project
    # descendant, includer or extender that answers one of those methods first may hand back another class.
    #
    # {#risky?} walks the receiver expression whole: parentheses, `begin` bodies, the rescue modifier, `if` and the
    # ternary, `&&` and `||`, a call's receiver, arguments and block. A local is followed to every write of it in its
    # local scope ({LocalSources}); an instance variable to every write of it in the bodies of `self`'s class and its
    # project ancestors ({IvarWrites}), and to any project descendant that writes it. A value is risky when it holds a
    # call that a lookup from a project descendant of the call's receiver class may answer first, or, where that class
    # cannot be typed, a call of a name the project defines anywhere; and when it holds a read no write can be followed
    # to (a class or global variable, `yield`, a local no write binds, an instance variable {IvarWrites} cannot list).
    class ValueSources
      # Where a value expression is read: the node holding its locals (a `def`, a class or module body, or the
      # program), the sides `self` may be there (nil when unknown), and the scope index typing its nodes (nil for a
      # body read from another parse, where only `self`'s calls are typed).
      Frame = Data.define(:root, :sides, :index, :scope)

      # Reads no write can be followed to.
      UNKNOWN_READS = [
        Prism::ClassVariableReadNode, Prism::GlobalVariableReadNode, Prism::YieldNode, Prism::BackReferenceReadNode,
        Prism::NumberedReferenceReadNode
      ].freeze

      # @param reads — the {ReceiverReads} that answers whether a project descendant answers a call first.
      def initialize(reads:, scope:, sites:, ancestry:)
        @reads = reads
        @scope = scope
        @ancestry = ancestry
        @locals = {}.compare_by_identity
        @ivars = IvarWrites.new(sites)
      end

      # Whether some value `node`, read in `frame`, may hold comes from a call some project descendant may answer
      # first, or from a read no write can be followed to.
      def risky?(node, frame)
        seen = Set.new
        work = [[node, frame]]
        until work.empty?
          current, at = work.pop
          return true if expression_risky?(current, at, seen, work)
        end
        false
      end

      # {IvarWrites#of}.
      def ivar_writes(owner, ivar) = @ivars.of(owner, ivar)

      private

      # The scope gate is a guard: a value expression holds no `def` or body whose value it takes.
      def expression_risky?(root, frame, seen, work)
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
        when Prism::InstanceVariableReadNode then ivar_risky?(node.name, frame, seen, work)
        when *UNKNOWN_READS then true
        else false
        end
      end

      def call_risky?(call, frame)
        receiver = call.receiver
        return false if receiver.is_a?(Prism::ConstantReadNode) || receiver.is_a?(Prism::ConstantPathNode)

        sides = if receiver.nil? || receiver.is_a?(Prism::SelfNode) then frame.sides
                elsif frame.index then typed_sides(receiver, frame)
                end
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

        sources.each { |source| work << [source, frame] unless source == LocalSources::SAFE }
        false
      end

      # Queues the writes of an instance variable in `self`'s classes and their project ancestors; true where a
      # descendant may write it or a body cannot be listed. An unknown `self` is a guard: the verdict reads an
      # ivar-rooted receiver there as `site.unknown-self` first.
      def ivar_risky?(ivar, frame, seen, work)
        return false unless seen.add?([:ivar, frame.sides, ivar])
        return true unless frame.sides.is_a?(Array)
        return true if frame.sides.any? { |side| @reads.ivar_written_below?(side, ivar) }

        owners = frame.sides.flat_map { |side| @ancestry.ancestors(*side) }.map(&:first).uniq
        owners.each do |owner|
          writes = @ivars.of(owner, ivar)
          return true if writes == IvarWrites::UNKNOWN

          sides = [[owner, :instance], [owner, :singleton]]
          writes.each { |value, root| work << [value, Frame.new(root: root, sides: sides, index: nil, scope: nil)] }
        end
        false
      end
    end
  end
end
