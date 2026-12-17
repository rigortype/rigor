# frozen_string_literal: true

require "prism"
require_relative "certainty"

module Rigor
  module Inference
    module ScopeIndexer
      # ADR-58 WD3 amendment (#4011) — an ivar the instance `initialize` definitely assigns non-nil through an
      # unconditional same-class call (`def initialize = reset` beside `def reset = @n = 0`) is a constructor write,
      # as a direct `@n = 0` in `initialize` is: {.credit!} adds it to the class's `init_writes`, so the
      # read-before-write `nil` stays out of the union. The proof is WD3's: the per-class summary
      # `build_method_assign_effects` and the suffix analysis `dead_transient_nil_writes` reads, run over the whole
      # `initialize` body.
      #
      # A direct write gives a sibling method's read nothing to see before it, but a credited call runs code while the
      # ivar is still unset, so the credit is withheld wherever that code may read it first or may not be the code
      # the table shows:
      #
      # - a statement of `initialize` up to and including the assigning one, or a same-class method those
      #   statements call (transitively, the assigning callee included), reads the ivar before writing it
      #   (`def reset = (log(@count) if @count; @count = 0)`);
      # - such code runs object code the table does not follow: a `super`, a `yield`, a reflective call on the
      #   object (`send`, `method`, `instance_exec`, …), `self` handed to other code, or a self call the class's
      #   own defs do not answer (an inherited or mixed-in method may call back), bar {SAFE_CALLS};
      # - such a def, or `initialize`, is a possible one (under a condition, in a loop, …; {Certainty});
      # - a reached name is aliased, defined, undefined or made an attribute by other means anywhere in the file
      #   (`alias_method`, `define_method`, `attr_reader`, …), which may replace the def the table shows;
      # - the owner is a module, or the file names the class as a constant anywhere but its own header (a
      #   subclass, `Class.new(C)`, `C.class_eval`, `C.send(:prepend, …)`, `D = C`), or prepends a module to it
      #   from its body: any of these may put another def in front of a callee.
      #
      # It runs once per file after the walk, over the instance-def table `collect_class_method_defs` builds, and
      # borrows the census's own statement analysis from {ClassIvarIndex} (`indexer`). Credit-only: it never removes
      # an entry. A plugin-declared initializer is not credited this way.
      module CtorCallCredit
        # Calls on the implicit or `self` receiver that run object code by a name or a block the def table does not
        # follow.
        REFLECTIVE_CALLS = %i[send public_send __send__ method public_method instance_exec instance_eval
                              define_singleton_method].to_set.freeze
        private_constant :REFLECTIVE_CALLS

        # Self calls that resolve outside the class without running its code.
        SAFE_CALLS = %i[raise fail puts print p pp warn format sprintf printf require require_relative loop lambda
                        proc block_given? freeze frozen? nil? is_a? kind_of? instance_of? Integer Float String Array
                        Hash Rational Complex catch throw].to_set.freeze
        private_constant :SAFE_CALLS

        # Class-body calls whose symbol arguments name methods they alias, define, remove or turn into attributes.
        REDEFINERS = %i[alias_method define_method attr attr_reader attr_writer attr_accessor remove_method
                        undef_method].to_set.freeze
        private_constant :REDEFINERS

        # Nodes that run object code, or hand the object on, where a def table cannot follow.
        OPAQUE_NODES = [Prism::SuperNode, Prism::ForwardingSuperNode, Prism::YieldNode, Prism::SelfNode].freeze
        private_constant :OPAQUE_NODES

        # Where a body walk stops: a nested def, class or module is not this method's code.
        BARRIERS = [Prism::DefNode, Prism::ClassNode, Prism::ModuleNode].freeze
        private_constant :BARRIERS

        # One file's credit: WD3's summary, the instance-def table, the borrowed indexer, the per-def facts, and the
        # file-wide facts (the extended classes and the possible nodes) computed once on first need.
        class Run
          def initialize(effects, defs, indexer, root)
            @effects = effects
            @defs = defs
            @indexer = indexer
            @root = root
            @facts = {}.compare_by_identity
          end

          def credit(class_name, init, init_set)
            summary = @effects[class_name]
            return [] if summary.nil? || summary.empty? || init.body.nil? || extended?(class_name) || possible?(init)

            statements = @indexer.send(:top_level_statements, init.body)
            candidates = summary.each_value.reduce(Set.new) { |acc, ivars| acc.merge(ivars) }
            candidates.select do |ivar|
              next false if init_set&.include?(ivar)
              next false unless @indexer.send(:suffix_definitely_assigns?, statements, 0, ivar, class_name, @effects)

              !read_during_construction?(statements, ivar, class_name)
            end
          end

          private

          # True when the statements of `initialize` up to the one that assigns `ivar`, or a same-class method they
          # call, may read `ivar` before writing it, or run code the table does not follow.
          def read_during_construction?(statements, ivar, class_name)
            prefix = statement_prefixes(statements, class_name)
            last = statements.index do |stmt|
              @indexer.send(:statement_assignment_outcome, stmt, ivar, class_name, @effects) == :assigned
            end
            facts = prefix[last || (statements.size - 1)]
            facts[:opaque] || facts[:read_first].include?(ivar) || callee_reads_first?(facts[:calls], ivar, class_name)
          end

          # Per statement of `initialize`, what the statements up to and including it read before writing, call, and
          # whether one runs code the table does not follow; none of it depends on the ivar asked about.
          def statement_prefixes(statements, class_name)
            (@prefixes ||= {}.compare_by_identity)[statements] ||= begin
              read_first = Set.new
              seen_writes = Set.new
              calls = []
              opaque = false
              statements.map do |stmt|
                @indexer.send(:detect_read_before_write, stmt, seen_writes, read_first, class_name)
                CtorCallCredit.self_call_names(stmt, calls)
                opaque ||= CtorCallCredit.opaque?(stmt)
                { read_first: read_first.dup, calls: calls.dup, opaque: opaque }
              end
            end
          end

          # The closure of same-class methods `calls` reach is the same for every ivar whose assigning statement is the
          # same, so it is summarised once per class and starting call set: whether any of them is unsafe, and the
          # union of what they read before writing.
          def callee_reads_first?(calls, ivar, class_name)
            closure = (@closures ||= {})[[class_name, calls.uniq.sort]] ||= closure_of(calls, class_name)
            closure[:unsafe] || closure[:read_first].include?(ivar)
          end

          def closure_of(calls, class_name)
            own_defs = @defs.fetch(class_name)
            pending = calls.dup
            visited = Set.new
            read_first = Set.new
            until pending.empty?
              name = pending.pop
              next unless visited.add?(name)

              return { unsafe: true } if redefined?(name)

              def_node = own_defs[name]
              next if def_node.nil? && SAFE_CALLS.include?(name)
              return { unsafe: true } if def_node.nil?

              facts = facts_of(def_node, class_name)
              return { unsafe: true } if facts[:unsafe]

              read_first.merge(facts[:read_first])
              pending.concat(facts[:calls])
            end
            { unsafe: false, read_first: read_first }
          end

          # What a reached def says about every ivar at once: its read-before-write set, its self calls, and whether
          # it is possible or runs code the table does not follow.
          def facts_of(def_node, class_name)
            @facts[def_node] ||= begin
              read_first = Set.new
              body = def_node.body
              @indexer.send(:detect_read_before_write, body, Set.new, read_first, class_name) if body
              { read_first: read_first, calls: CtorCallCredit.self_call_names(body, []),
                unsafe: possible?(def_node) || CtorCallCredit.opaque?(body) }
            end
          end

          def possible?(node)
            (@possible ||= Certainty.possible_nodes(@root)).include?(node)
          end

          def redefined?(name)
            (@redefined ||= CtorCallCredit.redefined_names(@root)).include?(name)
          end

          def extended?(class_name)
            (@extended ||= CtorCallCredit.extended_names(@root)).include?(class_name.split("::").last)
          end
        end
        private_constant :Run

        module_function

        def credit!(init_writes, effects, defs, indexer, root)
          run = nil
          defs.each do |class_name, methods|
            init = methods[:initialize]
            next if init.nil? || effects[class_name].nil?

            run ||= Run.new(effects, defs, indexer, root)
            credited = run.credit(class_name, init, init_writes[class_name])
            (init_writes[class_name] ||= Set.new).merge(credited) unless credited.empty?
          end
        end

        # True when `node` runs object code a def table cannot follow: a `super`, a `yield`, a {REFLECTIVE_CALLS}
        # call on the object, or `self` anywhere but as a call's receiver (an argument, a value, an element).
        def opaque?(node)
          return false unless node.is_a?(Prism::Node)
          return false if BARRIERS.any? { |klass| node.is_a?(klass) }
          return true if OPAQUE_NODES.any? { |klass| node.is_a?(klass) }

          children = node.compact_child_nodes
          if self_call?(node)
            return true if REFLECTIVE_CALLS.include?(node.name)

            children -= [node.receiver]
          end
          children.any? { |child| opaque?(child) }
        end

        def self_call?(node)
          node.is_a?(Prism::CallNode) && (node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode))
        end

        # The last segments of the classes the file may extend below their own defs: every module, every constant the
        # file reads (a `class X < C` superclass, `Class.new(C)`, `C.class_eval`, `D = C`; a path counts by its last
        # segment, its namespace not at all), and the class an implicit or `self` `prepend` in a body names. Read by
        # the last segment alone, a name may match an unrelated class, which only withholds a credit.
        def extended_names(root, prefix = [], acc = Set.new)
          return acc unless root.is_a?(Prism::Node)

          case root
          when Prism::ClassNode, Prism::ModuleNode
            name = last_segment(root.constant_path)
            acc << name if root.is_a?(Prism::ModuleNode)
            extended_names(root.superclass, prefix, acc) if root.is_a?(Prism::ClassNode)
            extended_names(root.body, prefix + [name], acc)
            return acc
          when Prism::ConstantReadNode, Prism::ConstantPathNode
            acc << root.name.to_s
            return acc
          when Prism::CallNode
            acc << prefix.last if root.name == :prepend && prefix.last && self_call?(root)
          end
          root.compact_child_nodes.each { |child| extended_names(child, prefix, acc) }
          acc
        end

        # The method names an `alias`, or a {REDEFINERS} call's symbol or string argument, names anywhere in the file.
        def redefined_names(node, acc = Set.new)
          return acc unless node.is_a?(Prism::Node)

          case node
          when Prism::AliasMethodNode
            [node.new_name, node.old_name].each { |n| acc << n.unescaped.to_sym if n.respond_to?(:unescaped) }
          when Prism::UndefNode
            node.names.each { |n| acc << n.unescaped.to_sym if n.respond_to?(:unescaped) }
          when Prism::CallNode
            record_redefined(node, acc) if REDEFINERS.include?(node.name)
          end
          node.compact_child_nodes.each { |child| redefined_names(child, acc) }
          acc
        end

        def record_redefined(call, acc)
          call.arguments&.arguments&.each do |arg|
            next unless arg.is_a?(Prism::SymbolNode) || arg.is_a?(Prism::StringNode)

            name = arg.unescaped.to_sym
            acc << name
            acc << :"#{name}=" if %i[attr_writer attr_accessor].include?(call.name)
          end
        end

        def last_segment(node) = node.slice.split("::").last

        # The names of the calls on the implicit or `self` receiver in `node`, blocks included, stopping at a nested
        # def, class or module.
        def self_call_names(node, acc)
          return acc unless node.is_a?(Prism::Node)
          return acc if BARRIERS.any? { |klass| node.is_a?(klass) }

          acc << node.name if self_call?(node)
          node.compact_child_nodes.each { |child| self_call_names(child, acc) }
          acc
        end
      end
    end
  end
end
