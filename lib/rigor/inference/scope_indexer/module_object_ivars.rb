# frozen_string_literal: true

require "prism"
require_relative "../module_function_state"

module Rigor
  module Inference
    module ScopeIndexer
      # Issue #3635 — the ivars of a module whose body's own writes the class ivar census ({ClassIvarIndex}) may join
      # into its entries. A module's instance `def` that also runs on the module object reads the ivars the module
      # body writes, so `@done = false` in the body beside `return if @done; @done = true` in a module function reads
      # `bool`, not `true`. {.joinable} is the one function another file calls; it reads only the body's nodes and
      # {ModuleFunctionState}, and requires nothing of the indexer.
      module ModuleObjectIvars
        module_function

        # `:all` when the body has a receiverless or `self.` `extend self`, every instance `def` then running on the
        # module object too. Otherwise the ivars a module function writes, less those an instance-only `def` reads
        # (#3681 review): such a `def` runs only on an includer's instance, which never holds the body's value, so
        # joining it there would read `"a" | 1` in a `def get = @x` whose instance only holds `1`. The module functions
        # are the singleton def-node table's reading ({ModuleFunctionState.each_singleton_sibling} and
        # {ModuleFunctionState.each_singleton_copy}): a direct `def` a bare `module_function` covers with no reset
        # between, a `def` passed to `module_function`, and a `def` a named `module_function :x` copies. A body with a
        # body-level `rescue` reads no statements and joins nothing. Without `extend self`, `single: false` (a module
        # with another body in the project, #3681 review) joins nothing either: that body may hold an instance-only
        # `def` that reads the ivar, and this reads one body.
        def joinable(body, single: true)
          statements = body.is_a?(Prism::StatementsNode) ? body.body : []
          return :all if statements.any? { |stmt| extends_self?(stmt) }
          return Set.new unless single

          module_functions = Set.new.compare_by_identity
          ModuleFunctionState.each_singleton_sibling(statements) do |stmt, module_function_on, named_call|
            module_functions.merge(module_function_defs(stmt, statements, module_function_on, named_call))
          end
          written = Set.new
          module_functions.each { |def_node| collect_ivars(def_node.body, WRITES, written) }
          read_elsewhere = Set.new
          each_instance_def(body) do |def_node|
            collect_ivars(def_node.body, READS, read_elsewhere) unless module_functions.include?(def_node)
          end
          written - read_elsewhere
        end

        # A receiverless or `self.` `extend self`.
        def extends_self?(stmt)
          return false unless stmt.is_a?(Prism::CallNode) && stmt.name == :extend
          return false unless stmt.receiver.nil? || stmt.receiver.is_a?(Prism::SelfNode)

          args = stmt.arguments&.arguments
          args&.size == 1 && args.first.is_a?(Prism::SelfNode)
        end

        # The `def`s one statement of {.joinable}'s walk makes module functions.
        def module_function_defs(stmt, statements, module_function_on, named_call)
          if named_call
            copied = []
            ModuleFunctionState.each_singleton_copy(stmt, statements) { |_name, def_node| copied << def_node }
            stmt.arguments.arguments.grep(Prism::DefNode) + copied
          elsif module_function_on == true && stmt.is_a?(Prism::DefNode) && stmt.receiver.nil?
            [stmt]
          else
            []
          end
        end

        # Every receiverless `def` in the body, at any depth outside a nested declaration or `class <<` body.
        def each_instance_def(node, &)
          return unless node.is_a?(Prism::Node)
          return if DECLARATIONS.any? { |klass| node.is_a?(klass) }
          return yield(node) if node.is_a?(Prism::DefNode) && node.receiver.nil?
          return if node.is_a?(Prism::DefNode)

          node.compact_child_nodes.each { |child| each_instance_def(child, &) }
        end

        # Adds to `acc` the name of every node of `kinds` under `node`, stopping at a nested `def` or declaration.
        def collect_ivars(node, kinds, acc)
          return unless node.is_a?(Prism::Node)
          return if node.is_a?(Prism::DefNode) || DECLARATIONS.any? { |klass| node.is_a?(klass) }

          case node
          when Prism::InstanceVariableReadNode, Prism::InstanceVariableWriteNode, Prism::InstanceVariableOrWriteNode,
               Prism::InstanceVariableAndWriteNode, Prism::InstanceVariableOperatorWriteNode,
               Prism::InstanceVariableTargetNode
            acc << node.name if kinds.include?(node.class)
          end
          node.compact_child_nodes.each { |child| collect_ivars(child, kinds, acc) }
        end

        DECLARATIONS = [Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode].freeze
        WRITES = [Prism::InstanceVariableWriteNode, Prism::InstanceVariableOrWriteNode,
                  Prism::InstanceVariableAndWriteNode, Prism::InstanceVariableOperatorWriteNode,
                  Prism::InstanceVariableTargetNode].freeze
        READS = [Prism::InstanceVariableReadNode, Prism::InstanceVariableOrWriteNode,
                 Prism::InstanceVariableAndWriteNode, Prism::InstanceVariableOperatorWriteNode].freeze
        private_constant :DECLARATIONS, :WRITES, :READS
        private_class_method :extends_self?, :module_function_defs, :each_instance_def, :collect_ivars
      end
    end
  end
end
