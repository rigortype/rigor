# frozen_string_literal: true

require "prism"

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
      # ivar is still unset. So no credit is given when code that runs during construction, up to the assigning
      # statement, may read the ivar before writing it: a statement of `initialize` up to and including that one, or
      # any same-class method those statements call, transitively (the callee itself included, as in
      # `def reset = (log(@count) if @count; @count = 0)`). A callee that a subclass declared in the file also
      # defines may be overridden there without the write (a template-method hook), so it credits nothing either.
      #
      # It runs once per file after the walk, over the instance-def table `collect_class_method_defs` builds, and
      # borrows the census's own statement analysis from {ClassIvarIndex} (`indexer`). Credit-only: it never removes
      # an entry. A plugin-declared initializer is not credited this way.
      module CtorCallCredit
        # What one class's credit reads: its name, WD3's per-class summary table, the class's instance defs, the
        # instance defs of the subclasses the file declares, and the indexer whose statement analysis it borrows.
        Context = Data.define(:class_name, :effects, :own_defs, :overriders, :indexer) do
          def call(name, *) = indexer.send(name, *)
        end
        private_constant :Context

        module_function

        def credit!(init_writes, effects, defs, indexer, root)
          subclasses = nil
          defs.each do |class_name, methods|
            init = methods[:initialize]
            next if init&.body.nil? || effects[class_name].nil? || effects[class_name].empty?

            subclasses ||= subclass_table(root)
            overriders = descendants(class_name, subclasses).filter_map { |name| defs[name] }
            context = Context.new(class_name, effects, methods, overriders, indexer)
            credited = credited_ivars(init, context, init_writes[class_name])
            (init_writes[class_name] ||= Set.new).merge(credited) unless credited.empty?
          end
        end

        def credited_ivars(init, context, init_set)
          statements = context.call(:top_level_statements, init.body)
          candidates = context.effects[context.class_name].each_value.reduce(Set.new) { |acc, ivars| acc.merge(ivars) }
          candidates.select do |ivar|
            next false if init_set&.include?(ivar)
            next false unless context.call(:suffix_definitely_assigns?, statements, 0, ivar, context.class_name,
                                           context.effects)

            !read_during_construction?(statements, ivar, context)
          end.to_set
        end

        # True when the statements of `initialize` up to the one that assigns `ivar`, or a same-class method they
        # call (transitively), may read `ivar` before writing it, or when a subclass the file declares defines such a
        # callee too.
        def read_during_construction?(statements, ivar, context)
          calls = []
          read_first = Set.new
          seen_writes = Set.new
          statements.each do |stmt|
            context.call(:detect_read_before_write, stmt, seen_writes, read_first, context.class_name)
            self_call_names(stmt, calls)
            outcome = context.call(:statement_assignment_outcome, stmt, ivar, context.class_name, context.effects)
            break if outcome == :assigned
          end
          read_first.include?(ivar) || callee_reads_first?(calls, ivar, context)
        end

        def callee_reads_first?(calls, ivar, context)
          visited = Set.new
          until calls.empty?
            name = calls.pop
            next unless visited.add?(name)
            return true if context.overriders.any? { |table| table.key?(name) }

            def_node = context.own_defs[name]
            next if def_node&.body.nil?

            read_first = Set.new
            context.call(:detect_read_before_write, def_node.body, Set.new, read_first, context.class_name)
            return true if read_first.include?(ivar)

            self_call_names(def_node.body, calls)
          end
          false
        end

        # `{superclass's last segment => [subclass name, ...]}` for every `class X < Y` the file declares, each named
        # by its lexical nesting. A superclass read by its last segment alone may match an unrelated class of the same
        # short name, which only withholds a credit.
        def subclass_table(root, prefix = [], acc = Hash.new { |hash, key| hash[key] = [] })
          return acc unless root.is_a?(Prism::Node)

          if root.is_a?(Prism::ClassNode) || root.is_a?(Prism::ModuleNode)
            name = prefix + [root.constant_path.slice]
            if root.is_a?(Prism::ClassNode) && root.superclass
              acc[root.superclass.slice.split("::").last] << name.join("::")
            end
            subclass_table(root.body, name, acc)
          else
            root.compact_child_nodes.each { |child| subclass_table(child, prefix, acc) }
          end
          acc
        end

        # Every class the table says inherits from `class_name`, transitively.
        def descendants(class_name, table)
          found = []
          queue = [class_name.split("::").last]
          until queue.empty?
            table.fetch(queue.shift, []).each do |name|
              next if found.include?(name)

              found << name
              queue << name.split("::").last
            end
          end
          found
        end

        # The names of the calls on the implicit or `self` receiver in `node`, blocks included, stopping at a nested
        # def, class or module.
        def self_call_names(node, acc)
          return acc unless node.is_a?(Prism::Node)
          return acc if node.is_a?(Prism::DefNode) || node.is_a?(Prism::ClassNode) || node.is_a?(Prism::ModuleNode)

          if node.is_a?(Prism::CallNode) && (node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode))
            acc << node.name
          end
          node.compact_child_nodes.each { |child| self_call_names(child, acc) }
          acc
        end
      end
    end
  end
end
