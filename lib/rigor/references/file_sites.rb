# frozen_string_literal: true

require "prism"

module Rigor
  module References
    # ADR-136 WD3 — what tier 2 reads of one Ruby file's tree besides types: the node behind each tier-1 row that
    # needs a typed verdict, keyed by the row's start offset, and the lexical facts the verdict reads.
    #
    # - A call, attribute write, compound write or call target, by the start of its message.
    # - A `def`, by the start of its name, with the body it is written in, when that is a class or module body (or
    #   `class << self` inside one) with nothing between: the last segment of the body's header as written, whether it
    #   is a `module`, and the `def`'s side. The walk names no class: an owner is discovery's
    #   (`DefinitionSites#def_key`); the written segment only lets a module of a file the fold did not read be matched
    #   against the mixin scan.
    # - A `super`, by its keyword, with the `def` it is written in and whether a block stands between them.
    #
    # Each call carries whether it is written at the top level (no class, module or `def` around it), and whether its
    # receiver is rooted at a local that a loop, block or lambda of the same `def` writes (`site.fragile-flow`).
    class FileSites
      # One `def`: the node, the last segment of its body's header as written, its side, and whether the body is a
      # `module`'s. `segment` and `side` are nil where no class or module body holds the `def` directly. `outer` is the
      # `def` it is written in ({Def}), or nil.
      Def = Data.define(:node, :segment, :side, :module, :outer)
      # One `super`: the node, its enclosing `def` ({Def}), and whether a block or lambda stands between them.
      Super = Data.define(:node, :def, :in_block)
      # One call-shaped node, the `def` it is written in ({Def}, or nil), the two lexical facts its verdict reads, and
      # the node holding its locals (`frame`: the innermost `def`, class, module or `class << …` body, or the program).
      Call = Data.define(:node, :def, :top_level, :fragile, :frame)
      # The nodes that open a local scope.
      SCOPE_GATES = [Prism::DefNode, Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode].freeze

      COMPOUND_WRITES = [Prism::CallOperatorWriteNode, Prism::CallOrWriteNode, Prism::CallAndWriteNode].freeze
      LOCAL_WRITES = [
        Prism::LocalVariableWriteNode, Prism::LocalVariableOperatorWriteNode, Prism::LocalVariableOrWriteNode,
        Prism::LocalVariableAndWriteNode, Prism::LocalVariableTargetNode
      ].freeze
      FLOW_SCOPES = [Prism::BlockNode, Prism::LambdaNode, Prism::WhileNode, Prism::UntilNode, Prism::ForNode].freeze

      attr_reader :calls, :defs, :supers

      # @param root — the file's Prism tree.
      def initialize(root)
        @calls = {}
        @defs = {}
        @supers = {}
        @pending = []
        @flow_writes = {}.compare_by_identity
        walk(root, [], nil, 0, root)
        @pending.each { |pending| record_call(*pending) }
      end

      # The `DefNode`s, by identity, that hold none of `calls` ({Call}) at any depth. Read from the lexical chain, not
      # from offsets: a heredoc's body lies outside the range of the `def` that opens it.
      def defs_without(calls)
        holding = Set.new.compare_by_identity
        calls.each do |call|
          site = call.def
          site = site.outer while site && holding.add?(site.node)
        end
        @defs.each_value.with_object(Set.new.compare_by_identity) do |site, without|
          without << site.node unless holding.include?(site.node)
        end
      end

      private

      # `frames` is the lexical context, innermost last: `[:body, name, module?]`, `[:def, Def]`, `[:block]` or
      # `[:opaque]` (a `class << expr` body). `def_node` is the enclosing `def` (or nil at the program level) and
      # `flow` how many loops, blocks and lambdas stand between it and the node; `holder` the node holding its locals.
      def walk(node, frames, def_node, flow, holder)
        frame = enter(node, frames, def_node, flow, holder)
        frames.push(frame) if frame
        inner_def = frame&.first == :def ? node : def_node
        inner_flow = if frame&.first == :def then 0
                     elsif FLOW_SCOPES.any? { |kind| node.is_a?(kind) } then flow + 1
                     else flow
                     end
        inner_holder = SCOPE_GATES.any? { |gate| node.is_a?(gate) } ? node : holder
        node.compact_child_nodes.each { |child| walk(child, frames, inner_def, inner_flow, inner_holder) }
      ensure
        frames.pop if frame
      end

      def enter(node, frames, def_node, flow, holder)
        note_local_write(node, def_node, flow)
        case node
        when Prism::ClassNode, Prism::ModuleNode then body_frame(node)
        when Prism::SingletonClassNode then node.expression.is_a?(Prism::SelfNode) ? [:singleton_body] : [:opaque]
        when Prism::DefNode then [:def, record_def(node, frames)]
        when Prism::BlockNode, Prism::LambdaNode then [:block]
        when Prism::SuperNode, Prism::ForwardingSuperNode then record_super(node, frames)
        when Prism::CallNode, Prism::CallTargetNode, *COMPOUND_WRITES then note_call(node, frames, def_node, holder)
        end
      end

      def body_frame(node)
        path = node.constant_path
        [:body, path.respond_to?(:name) ? path.name.to_s : nil, node.is_a?(Prism::ModuleNode)]
      end

      def record_def(node, frames)
        segment, side, is_module = def_body(node, frames)
        found = Def.new(node: node, segment: segment, side: side, module: is_module,
                        outer: frames.rfind { |frame| frame.first == :def }&.last)
        @defs[node.name_loc.start_offset] = found
        found
      end

      # A `def` written directly in a class or module body (or in `class << self` inside one): that body's segment.
      def def_body(node, frames)
        frame = frames.last
        singleton = frame&.first == :singleton_body
        frame = frames[-2] if singleton
        return [nil, nil, false] unless frame&.first == :body && frame[1]
        return [nil, nil, false] unless node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode)

        side = singleton || node.receiver ? :singleton : :instance
        [frame[1], side, frame[2]]
      end

      def record_super(node, frames)
        index = frames.rindex { |frame| frame.first == :def }
        return nil if index.nil?

        in_block = frames[(index + 1)..].any? { |frame| frame.first == :block }
        start = node.is_a?(Prism::SuperNode) ? node.keyword_loc.start_offset : node.location.start_offset
        @supers[start] = Super.new(node: node, def: frames[index][1], in_block: in_block)
        nil
      end

      # Calls are recorded after the walk, when every local write of their `def` is known.
      def note_call(node, frames, def_node, holder)
        enclosing = frames.rfind { |frame| frame.first == :def }&.last
        top_level = frames.none? { |frame| frame.first == :body } && def_node.nil?
        @pending << [node, enclosing, top_level, def_node, holder]
        nil
      end

      def record_call(node, enclosing, top_level, def_node, holder)
        location = node.message_loc
        return if location.nil?

        @calls[location.start_offset] = Call.new(node: node, def: enclosing, top_level: top_level,
                                                 fragile: fragile?(node.receiver, def_node), frame: holder)
      end

      def note_local_write(node, def_node, flow)
        return unless flow.positive? && LOCAL_WRITES.any? { |kind| node.is_a?(kind) }

        (@flow_writes[def_node || :program] ||= []) << node.name
      end

      # Whether `receiver` is rooted (through call receivers) at a local a loop, block or lambda of the same `def`
      # writes. Every such write counts, a block-local one included: a may-reading.
      def fragile?(receiver, def_node)
        receiver = receiver.receiver while receiver.is_a?(Prism::CallNode) && receiver.receiver
        return false unless receiver.is_a?(Prism::LocalVariableReadNode)

        (@flow_writes[def_node || :program] || []).include?(receiver.name)
      end
    end
  end
end
