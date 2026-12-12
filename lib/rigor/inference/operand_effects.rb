# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "captured_locals"
require_relative "element_read_widening"
require_relative "jump_targets"
require_relative "mutation_widening"
require_relative "receiver_alias"
require_relative "reflective_ivar_write"

module Rigor
  module Inference
    # Whether an expression `StatementEvaluator` would otherwise type as a pure value — a call's receiver or
    # argument, a literal, an interpolation, a `rescue` modifier — holds something the scope after it must see:
    # a variable write whose binding outlives the expression, or a `next` / `break` whose path a jump join
    # reads. Issue #1223: `out << (n += 1)` left `n` on its pre-write binding, straight-line and through
    # ADR-56's block write-back, and `puts(x && next)` never reached the block's `next` join.
    #
    # A local write counts only when it binds past every block and lambda it is nested in within the
    # expression (its `depth` reaches the expression's own scope): `puts(xs.map { |x| y = x })` binds `y` in
    # the block alone, while `puts(xs.each { t = 1 })` rebinds the outer `t`. Every instance-variable,
    # class-variable and global write counts wherever it is, and so does an index `||=` / `&&=` / `op=`,
    # whose store widens its receiver. A jump counts only where it targets the construct around the
    # expression ({JumpTargets}). A `def`, class or module body is a scope of its own, and `defined?`
    # evaluates nothing, so neither is looked into.
    #
    # An in-place mutation counts on the same terms as a write ({.outliving_mutation?}): a call to a name the
    # straight-line widening responds to ({MutationWidening::SHAPE_MUTATORS}) on a receiver naming a variable
    # that outlives the expression. The mutator's widening runs in the evaluator's post-call effects, which a
    # pure-value operand never reached, so a chained `b.push(2).size`, an argument `puts(b.push(2))` or
    # `d.map!.with_index { … }` left `b` / `d` on the literal their assignment wrote.
    #
    # Issue #3163 — a `def` inside a block or lambda of the expression is looked into for one thing: an in-place
    # mutation of an instance variable, class variable or global ({.method_mutation?}). The block may call the
    # method it defines, and the evaluator floors such a variable after the block
    # (`StatementEvaluator#floor_block_defined_method_mutations`), which it reaches only for an operand this module
    # answers for: `puts([1].each { def h; $buf << 1; end; h })`.
    #
    # Short-circuiting and allocation-free outside a mutator-named call: the evaluator asks it of every call's
    # operands, and asks it again of each operand it threads. A found effect stops the recursion without a
    # `return` out of the child block, which would allocate once per frame it unwinds and make a deep literal
    # quadratic.
    module OperandEffects
      LOCAL_WRITE_NODES = CapturedLocals::LOCAL_WRITE_NODES
      OUTLIVING_WRITE_NODES = (
        CapturedLocals::NON_LOCAL_WRITE_NODES |
        Set[Prism::IndexOrWriteNode, Prism::IndexAndWriteNode, Prism::IndexOperatorWriteNode]
      ).freeze
      INSTANCE_WRITE_NODES = Set[
        Prism::InstanceVariableWriteNode, Prism::InstanceVariableOperatorWriteNode,
        Prism::InstanceVariableOrWriteNode, Prism::InstanceVariableAndWriteNode, Prism::InstanceVariableTargetNode
      ].freeze
      GLOBAL_WRITE_NODES = Set[
        Prism::GlobalVariableWriteNode, Prism::GlobalVariableOperatorWriteNode, Prism::GlobalVariableOrWriteNode,
        Prism::GlobalVariableAndWriteNode, Prism::GlobalVariableTargetNode
      ].freeze
      COMPOUND_LOCAL_WRITES = Set[
        Prism::LocalVariableOperatorWriteNode, Prism::LocalVariableOrWriteNode, Prism::LocalVariableAndWriteNode
      ].freeze
      COMPOUND_INSTANCE_WRITES = Set[
        Prism::InstanceVariableOperatorWriteNode, Prism::InstanceVariableOrWriteNode,
        Prism::InstanceVariableAndWriteNode
      ].freeze
      JUMP_NODES = Set[Prism::NextNode, Prism::BreakNode].freeze
      SCOPE_NODES = Set[Prism::BlockNode, Prism::LambdaNode].freeze
      NON_LOCAL_READ_NODES = Set[
        Prism::InstanceVariableReadNode, Prism::ClassVariableReadNode, Prism::GlobalVariableReadNode
      ].freeze
      OPAQUE_NODES = Set[
        Prism::DefNode, Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode, Prism::DefinedNode
      ].freeze
      # A rescue modifier's fallback that reads no state.
      LITERAL_NODES = Set[
        Prism::NilNode, Prism::TrueNode, Prism::FalseNode, Prism::IntegerNode, Prism::FloatNode, Prism::StringNode,
        Prism::SymbolNode
      ].freeze
      private_constant :LITERAL_NODES, :LOCAL_WRITE_NODES, :OUTLIVING_WRITE_NODES, :INSTANCE_WRITE_NODES,
                       :GLOBAL_WRITE_NODES, :COMPOUND_LOCAL_WRITES,
                       :COMPOUND_INSTANCE_WRITES, :JUMP_NODES, :SCOPE_NODES, :NON_LOCAL_READ_NODES, :OPAQUE_NODES

      module_function

      def any?(node)
        node.is_a?(Prism::Node) && effect?(node, 0, true, false)
      end

      # True when the evaluator must thread `node`: {.any?}, or it holds a raise edge ({.raise_edge?}), whose clause is
      # entered from scopes only threading gives, or a literal `instance_variable_set`, whose write the call's own
      # post-effects make.
      def threads?(node)
        node.is_a?(Prism::Node) && effect?(node, 0, true, true)
      end

      # `nesting` counts the blocks and lambdas between `node` and the expression's root; `jumps` is false once
      # the walk has crossed a construct that retargets a jump; `edges` adds what {.threads?} counts.
      def effect?(node, nesting, jumps, edges)
        klass = node.class
        return true if LOCAL_WRITE_NODES.include?(klass) && node.depth >= nesting
        return true if OUTLIVING_WRITE_NODES.include?(klass)
        return true if jumps && JUMP_NODES.include?(klass)
        return true if klass == Prism::CallNode && outliving_mutation?(node, nesting)
        return block_defined_method_mutation?(node, nesting) if OPAQUE_NODES.include?(klass)

        child_effect?(node, nesting, jumps, edges)
      end

      def child_effect?(node, nesting, jumps, edges)
        return true if edges && nesting.zero? && raise_edge?(node)

        nesting += 1 if SCOPE_NODES.include?(node.class)
        jumps &&= !JumpTargets.boundary?(node)
        found = false
        node.rigor_each_child { |child| found ||= effect?(child, nesting, jumps, edges) }
        found
      end
      private_class_method :effect?, :child_effect?

      # ADR-139 R2 (#3789) — a `begin` with a rescue clause, or a rescue modifier whose fallback reads anything: the
      # clause is entered from the scopes the body raises from, which only threading the body gives. One in a block is
      # evaluated with the block's own statements. A literal `instance_variable_set` is the write no write node shows.
      def raise_edge?(node)
        case node
        when Prism::BeginNode then !node.rescue_clause.nil?
        when Prism::RescueModifierNode then !LITERAL_NODES.include?(node.rescue_expression.class)
        when Prism::CallNode then !ReflectiveIvarWrite.literal_name(node).nil?
        else false
        end
      end
      private_class_method :raise_edge?

      # Issue #3163 — the one effect an opaque node has: a `def` under a block or lambda whose body mutates a
      # non-local in place ({.method_mutation?}).
      def block_defined_method_mutation?(node, nesting)
        node.instance_of?(Prism::DefNode) && nesting.positive? && method_mutation?(node)
      end
      private_class_method :block_defined_method_mutation?

      # True when `node`, a `def` or anything in its body, holds a call or index write
      # that mutates an instance variable, class variable or global in place: a {MutationWidening::SHAPE_MUTATORS}
      # name, or an index `||=` / `&&=` / `op=`, on a read of one. A class or module body inside the method is not
      # looked into; a `def` nested in it is.
      def method_mutation?(node)
        klass = node.class
        if klass == Prism::CallNode
          return true if MutationWidening::SHAPE_MUTATORS.include?(node.name) && non_local_read?(node.receiver)
        elsif OUTLIVING_WRITE_NODES.include?(klass)
          return true if node.respond_to?(:receiver) && non_local_read?(node.receiver)
        elsif klass != Prism::DefNode && OPAQUE_NODES.include?(klass)
          return false
        end

        found = false
        node.rigor_each_child { |child| found ||= method_mutation?(child) }
        found
      end
      private_class_method :method_mutation?

      def non_local_read?(node)
        NON_LOCAL_READ_NODES.include?(node.class)
      end
      private_class_method :non_local_read?

      # True when `node` is a call the straight-line widening would answer for a variable that outlives the
      # expression: a {MutationWidening::SHAPE_MUTATORS} name on a receiver whose {ReceiverAlias.mutated_reads},
      # or the local an element read is rooted at ({ElementReadWidening.element_read_path}, `a[0] << e`), reach
      # past the blocks between `node` and the expression's root. A block's own local — its parameter, a name it
      # introduces — is that block's to widen.
      def outliving_mutation?(node, nesting)
        return false unless MutationWidening::SHAPE_MUTATORS.include?(node.name)

        receiver = node.receiver
        return false if receiver.nil? || receiver.is_a?(Prism::SelfNode)

        path = ElementReadWidening.element_read_path(receiver)
        return outliving_read?(path.first, nesting) if path

        ReceiverAlias.mutated_reads(receiver).any? { |read| outliving_read?(read, nesting) }
      end
      private_class_method :outliving_mutation?

      # A local read reaches the expression's own scope when its `depth` does; an `it` read is always the
      # innermost block's parameter, so only one outside every block in the expression does. An instance
      # variable, class variable or global always outlives it.
      def outliving_read?(read, nesting)
        case read
        when Prism::LocalVariableReadNode then read.depth >= nesting
        when Prism::ItLocalVariableReadNode then nesting.zero?
        else true
        end
      end
      private_class_method :outliving_read?

      # The locals (bare names), instance variables and globals (sigil-prefixed names, as {CapturedLocals.bind}
      # reads them) `node` writes on the terms {.any?} counts a write, in first-write order.
      def written_variables(node)
        names = []
        collect_written(node, 0, names) if node.is_a?(Prism::Node)
        names.uniq
      end

      # The locals and instance variables `node` reads, named as {.written_variables} names them. A compound write
      # (`x += 1`, `x ||= v`) reads the variable it writes.
      def read_variables(node)
        names = []
        collect_read(node, 0, names) if node.is_a?(Prism::Node)
        names.uniq
      end

      def collect_read(node, nesting, names)
        klass = node.class
        if klass == Prism::LocalVariableReadNode || COMPOUND_LOCAL_WRITES.include?(klass)
          names << node.name if node.depth >= nesting
        elsif klass == Prism::InstanceVariableReadNode || COMPOUND_INSTANCE_WRITES.include?(klass)
          names << node.name
        end
        return if OPAQUE_NODES.include?(klass)

        nesting += 1 if SCOPE_NODES.include?(klass)
        node.rigor_each_child { |child| collect_read(child, nesting, names) }
      end
      private_class_method :collect_read

      def collect_written(node, nesting, names)
        klass = node.class
        if LOCAL_WRITE_NODES.include?(klass)
          names << node.name if node.depth >= nesting
        elsif INSTANCE_WRITE_NODES.include?(klass) || GLOBAL_WRITE_NODES.include?(klass)
          names << node.name
        end
        return if OPAQUE_NODES.include?(klass)

        nesting += 1 if SCOPE_NODES.include?(klass)
        node.rigor_each_child { |child| collect_written(child, nesting, names) }
      end
      private_class_method :collect_written
    end
  end
end
