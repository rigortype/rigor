# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "captured_locals"
require_relative "indexed_narrowing"
require_relative "mutation_widening"

module Rigor
  module Inference
    # ADR-139 WD3's interim rule at a raise edge (#3106) — what the code a clause runs after writes by syntax. The raise
    # sources are the scopes the evaluator moved through, and some writes it never enters: an arm its single pass over a
    # `for` body folds away, a lambda's body and parameter defaults, the right side of `CONST ||= (x = 1)`. No source
    # shows such a write, so the identity test alone keeps the entry's value, and a condition on it folds.
    # `Scope#at_raise_edge` floors each name and fact of a {Writes} the scope it starts from holds, whether or not a
    # source shows the write: a write the sources show has moved its name, which floors by the identity test already,
    # and one that stored the identical object cannot be told from one a later iteration would change.
    #
    # Read from the whole part, a block's, a lambda's and a dead arm's statements included, less the body of a `def`,
    # `class` or `module`: calling a method the part defines is a call's effect, which no write scan covers. An
    # attribute write inside a block or a lambda is left to the sources, which know whether the frame runs it and on
    # which `self`.
    module UnshownWrites
      # What some parts write: `names`, the variables under their sigil, and `defaults`, those a `||=` writes;
      # `constants`, the last segment of each constant; `slots`, `[root, key, conditional]` of each index write or shape
      # mutator on a variable `root` (nil for a key that is no literal); and `chains`, `[root, method, conditional]` of
      # each attribute write on one. `conditional` marks a `||=`. A `||=` stores only over `nil` or `false`, so each
      # reader takes a block that says whether the value held there admits one.
      Writes = Data.define(:names, :defaults, :constants, :slots, :chains) do
        # Whether a write may have stored in the variable `name`.
        def name?(name) = names.include?(name) || (defaults.include?(name) && yield)

        # Whether an index write or a mutator on the variable `name` may have stored under `key`, or a write replaced
        # the object it holds.
        def slot?(name, key, &) = names.include?(name) || hit?(slots, name, key, &)

        # The same for an attribute write of `method_name`.
        def chain?(name, method_name, &) = names.include?(name) || hit?(chains, name, method_name, &)

        # Whether an index write or a mutator writes the object the variable `name` holds.
        def mutated?(name) = slots.any? { |root, _, _| root == name }

        private

        def hit?(rows, name, key)
          rows.any? do |root, written, conditional|
            root == name && (written.nil? || written == key) && (!conditional || yield)
          end
        end
      end

      CONSTANT_WRITE_NODES = Set[
        Prism::ConstantWriteNode, Prism::ConstantOrWriteNode, Prism::ConstantAndWriteNode,
        Prism::ConstantOperatorWriteNode, Prism::ConstantTargetNode, Prism::ConstantPathTargetNode
      ].freeze
      CONSTANT_PATH_WRITE_NODES = Set[
        Prism::ConstantPathWriteNode, Prism::ConstantPathOrWriteNode, Prism::ConstantPathAndWriteNode,
        Prism::ConstantPathOperatorWriteNode
      ].freeze
      INDEX_NODES = Set[
        Prism::IndexOrWriteNode, Prism::IndexAndWriteNode, Prism::IndexOperatorWriteNode, Prism::IndexTargetNode
      ].freeze
      ATTRIBUTE_NODES = Set[
        Prism::CallOrWriteNode, Prism::CallAndWriteNode, Prism::CallOperatorWriteNode, Prism::CallTargetNode
      ].freeze
      # The `||=` forms.
      CONDITIONAL_NODES = Set[
        Prism::LocalVariableOrWriteNode, Prism::InstanceVariableOrWriteNode, Prism::ClassVariableOrWriteNode,
        Prism::GlobalVariableOrWriteNode, Prism::IndexOrWriteNode, Prism::CallOrWriteNode
      ].freeze
      ROOT_NODES = Set[
        Prism::LocalVariableReadNode, Prism::InstanceVariableReadNode, Prism::ClassVariableReadNode,
        Prism::GlobalVariableReadNode
      ].freeze
      CLOSURE_NODES = Set[Prism::BlockNode, Prism::LambdaNode].freeze
      ATTRIBUTE_WRITER = /\A[A-Za-z_]\w*=\z/
      private_constant :CONSTANT_WRITE_NODES, :CONSTANT_PATH_WRITE_NODES, :INDEX_NODES, :ATTRIBUTE_NODES,
                       :CONDITIONAL_NODES, :ROOT_NODES, :CLOSURE_NODES, :ATTRIBUTE_WRITER

      module_function

      # The {Writes} of `parts`, nodes of one frame.
      def of(parts)
        writes = Writes.new(names: Set.new, defaults: Set.new, constants: Set.new, slots: Set.new, chains: Set.new)
        parts.each { |part| collect(part, 0, writes) }
        writes
      end

      # `nesting` counts the blocks and lambdas between the part and `node`: a local bound inside one of them is
      # another variable than the outer one of its name.
      def collect(node, nesting, writes)
        case node
        when Prism::DefNode then return node.receiver && collect(node.receiver, nesting, writes)
        when Prism::ClassNode then return node.superclass && collect(node.superclass, nesting, writes)
        when Prism::SingletonClassNode then return collect(node.expression, nesting, writes)
        when Prism::ModuleNode then return
        end

        record(node, nesting, writes)
        nesting += 1 if CLOSURE_NODES.include?(node.class)
        node.rigor_each_child { |child| collect(child, nesting, writes) }
      end
      private_class_method :collect

      def record(node, nesting, writes)
        klass = node.class
        if CapturedLocals::LOCAL_WRITE_NODES.include?(klass)
          record_name(node, writes) if node.depth >= nesting
        elsif CapturedLocals::NON_LOCAL_WRITE_NODES.include?(klass) then record_name(node, writes)
        elsif CONSTANT_WRITE_NODES.include?(klass) then writes.constants << node.name.to_s
        elsif CONSTANT_PATH_WRITE_NODES.include?(klass) then writes.constants << node.target.name.to_s
        elsif INDEX_NODES.include?(klass) || ATTRIBUTE_NODES.include?(klass) || klass == Prism::CallNode
          record_receiver_write(node, nesting, writes)
        end
      end
      private_class_method :record

      def record_name(node, writes)
        (CONDITIONAL_NODES.include?(node.class) ? writes.defaults : writes.names) << node.name
      end
      private_class_method :record_name

      # An index write, a shape mutator or an attribute write on a variable.
      def record_receiver_write(node, nesting, writes)
        root = node.receiver
        return unless ROOT_NODES.include?(root.class)
        return if root.is_a?(Prism::LocalVariableReadNode) && root.depth < nesting

        conditional = CONDITIONAL_NODES.include?(node.class)
        if mutates?(node)
          writes.slots << [root.name, written_key(node), conditional].freeze
        elsif nesting.zero? && (attribute = attribute_of(node))
          writes.chains << [root.name, attribute, conditional].freeze
        end
      end
      private_class_method :record_receiver_write

      def mutates?(node)
        return INDEX_NODES.include?(node.class) unless node.is_a?(Prism::CallNode)

        node.name == :[]= || MutationWidening::SHAPE_MUTATORS.include?(node.name)
      end
      private_class_method :mutates?

      # The literal key of an index write under one, or nil: a mutator, or an index with a splat, a range or any other
      # expression, may write every slot.
      def written_key(node)
        arguments = node.arguments&.arguments || []
        if node.is_a?(Prism::CallNode)
          return nil unless node.name == :[]=

          arguments = arguments[0...-1]
        end
        arguments.size == 1 ? IndexedNarrowing.stable_key(arguments.first) : nil
      end
      private_class_method :written_key

      def attribute_of(node)
        case node
        when Prism::CallTargetNode then node.name.to_s.chomp("=").to_sym
        when Prism::CallNode then node.name.to_s.chomp("=").to_sym if ATTRIBUTE_WRITER.match?(node.name)
        else node.read_name
        end
      end
      private_class_method :attribute_of
    end
  end
end
