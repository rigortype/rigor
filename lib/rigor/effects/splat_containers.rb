# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "local_ownership"

module Rigor
  module Effects
    # Where a method body reads the Array of its `*rest` or the Hash of its `**opts` while nothing else can hold that
    # object (issue #4440). Ruby builds both anew on every call, so a write through such a read changes nothing the
    # caller sees and carries no label. A write through any other read keeps the `writes-args` every parameter has, so
    # this only ever removes a label.
    #
    # A read is private until the container is **exposed**: by a read that does more than call a method on it or splat
    # its contents, by an assignment that does not allocate, or by a block parameter of the same name, which a scan
    # keyed on names cannot tell apart. `opts.delete(:a)` before `configure(opts)` is private, and after it is not.
    # What a call on the container returns or yields is not followed. The elements stay the caller's objects: this
    # answers for the container alone.
    class SplatContainers
      # Code that runs when something calls it. `END { … }` runs at exit.
      CLOSURES = [Prism::BlockNode, Prism::LambdaNode, Prism::PostExecutionNode].freeze
      LOOPS = [Prism::WhileNode, Prism::UntilNode, Prism::ForNode].freeze
      REBINDING_PARAMETERS = [
        Prism::RequiredParameterNode, Prism::OptionalParameterNode, Prism::RequiredKeywordParameterNode,
        Prism::OptionalKeywordParameterNode, Prism::BlockParameterNode
      ].freeze
      RECEIVER_NODES = [
        Prism::CallNode, Prism::IndexOperatorWriteNode, Prism::IndexOrWriteNode, Prism::IndexAndWriteNode,
        Prism::CallOperatorWriteNode, Prism::CallOrWriteNode, Prism::CallAndWriteNode
      ].freeze
      ASSIGNMENTS = [
        Prism::LocalVariableWriteNode, Prism::LocalVariableOperatorWriteNode, Prism::LocalVariableOrWriteNode,
        Prism::LocalVariableAndWriteNode, Prism::LocalVariableTargetNode
      ].freeze
      private_constant :CLOSURES, :LOOPS, :REBINDING_PARAMETERS, :RECEIVER_NODES, :ASSIGNMENTS

      # A read whose parent is `call`, and whether a closure that may run later holds it.
      Read = Data.define(:node, :call, :deferred)
      private_constant :Read

      NONE = Set.new.compare_by_identity.freeze
      private_constant :NONE

      # @return the `LocalVariableReadNode`s of `body` that read a private container, compared by identity.
      def self.private_reads(body, parameters, singleton:)
        return NONE unless body && parameters.is_a?(Prism::ParametersNode)

        names = [parameters.rest, parameters.keyword_rest].filter_map do |parameter|
          parameter.name if parameter.respond_to?(:name)
        end
        names.empty? ? NONE : new(names, singleton).private_reads(body, parameters)
      end

      def initialize(names, singleton)
        @names = names
        @singleton = singleton
        @reads = []
        @exposed_at = {}
      end

      # The defaults of the other parameters run before the body.
      def private_reads(body, parameters)
        collect(parameters, nil, false)
        collect(body, nil, false)
        @reads.each_with_object(Set.new.compare_by_identity) do |read, found|
          exposed_at = @exposed_at[read.node.name]
          private = exposed_at.nil? || (!read.deferred && read.call.location.end_offset <= exposed_at)
          found << read.node if private
        end
      end

      private

      # `region` is the offset an exposure at this position counts from. Inside a construct that can run its parts
      # again or out of source order it is the construct's start, since a write above the exposure may run after it.
      def collect(node, region, deferred)
        region ||= node.location.start_offset if reorders?(node)
        deferred ||= CLOSURES.include?(node.class)
        note_rebinding(node, region)
        node.rigor_each_child do |child|
          # A nested `def` has locals of its own; only the object in `def object.name` is read here.
          next note_read(child, child.receiver, region, deferred) if child.is_a?(Prism::DefNode)

          note_read(node, child, region, deferred)
          collect(child, region, deferred)
        end
      end

      def note_read(parent, read, region, deferred)
        return unless read.is_a?(Prism::LocalVariableReadNode) && @names.include?(read.name)
        return if parent.is_a?(Prism::SplatNode) || parent.is_a?(Prism::AssocSplatNode)

        if RECEIVER_NODES.include?(parent.class) && parent.receiver.equal?(read)
          @reads << Read.new(node: read, call: parent, deferred: deferred)
        else
          expose(read.name, region || read.location.start_offset)
        end
      end

      def note_rebinding(node, region)
        rebinds = REBINDING_PARAMETERS.include?(node.class) ||
                  (ASSIGNMENTS.include?(node.class) && !allocating_write?(node))
        expose(node.name, region || node.location.start_offset) if rebinds && @names.include?(node.name)
      end

      def allocating_write?(node)
        node.is_a?(Prism::LocalVariableWriteNode) && LocalOwnership.allocation?(node.value, singleton: @singleton)
      end

      def expose(name, offset)
        @exposed_at[name] = [@exposed_at[name], offset].compact.min
      end

      def reorders?(node)
        case node
        when *LOOPS then true
        # A heredoc's body is evaluated where it opens, ahead of the rest of that line.
        when Prism::InterpolatedStringNode, Prism::InterpolatedXStringNode then node.heredoc?
        when Prism::IfNode, Prism::UnlessNode then modifier?(node)
        when Prism::BeginNode then !node.rescue_clause.nil? && retries?(node)
        else false
        end
      end

      # `opts[:a] = 1 if check(opts)` runs its condition first.
      def modifier?(node)
        statements = node.statements
        !statements.nil? && statements.location.start_offset < node.predicate.location.start_offset
      end

      def retries?(node)
        return true if node.is_a?(Prism::RetryNode)

        node.compact_child_nodes.any? { |child| retries?(child) }
      end
    end
  end
end
