# frozen_string_literal: true

require "prism"

require_relative "../../source/node_children"

module Rigor
  module Inference
    module RemoverHolderScan
      # Issue #4185 — the one call answer a local may be bound to without being another name for a collection some
      # other holder writes: `a = s.items` may hand out the very Array `s` keeps, so `a` counts as its only name just
      # where the body gives nothing else the chance to reach it. The value must be `owner.selector(…)` on a bare local,
      # and:
      #
      # - `selector` is called once in the body, whatever the receiver, outside any loop or block (a lambda captures
      #   `owner`);
      # - nothing reads `owner` after the binding, no closure that may run later captures it, and it is itself bound to
      #   no value that reads a local (`st = Holder.new(list)`), nor handed on whole anywhere (`w = Wrap.new(owner)`);
      # - nothing reads a local that any call on `owner` was given (`s.keep(list)`, `s.list = list`), or a local that
      #   shares a binding with one (`x = list`), after the binding, and no such closure captures it.
      #
      # That `selector` is no core collection's own is the scope's to say ({NilRemoval.foreign?}).
      module SoleAnswer
        # A local `local` bound to the answer of `call` on the local `owner`; the binding ends at `offset`.
        Binding = Data.define(:local, :call, :owner, :offset)
        # What may run a call in it more than once.
        REPEATED = [Prism::WhileNode, Prism::UntilNode, Prism::ForNode, Prism::BlockNode].freeze
        private_constant :REPEATED

        module_function

        # The binding `local = value` makes when `value` is a call on a bare local, or nil.
        def binding_of(local, value, offset)
          return nil unless value.is_a?(Prism::CallNode)

          owner = RemoverHolderScan.unparenthesised(value.receiver)
          Binding.new(local:, call: value, owner: owner.name, offset:) if owner.is_a?(Prism::LocalVariableReadNode)
        end

        # The bindings {NilRemoval::Collector} `collected` in `body` that qualify.
        def among(collected, body)
          return collected.answers if collected.answers.empty?

          uses = Uses.new(body)
          collected.answers.select { |binding| sole?(binding, uses, collected) }
        end

        def sole?(binding, uses, collected)
          owner = binding.owner
          links = collected.links
          return false if uses.repeated?(binding.call) || collected.handed.include?(owner)
          return false if links.any? { |bound, _| bound.include?(owner) }

          others = connected(uses.given_to(owner), links, [owner, binding.local])
          [owner, *others].none? { |name| collected.captured.include?(name) || uses.read_after?(name, binding.offset) }
        end

        # `names` and every local a chain of bindings ties to one of them, except through the locals `apart`.
        def connected(names, links, apart)
          reached = names - apart
          loop do
            size = reached.size
            links.each do |bound, read|
              group = (bound | read) - apart
              reached |= group if group.intersect?(reached)
            end
            return reached if reached.size == size
          end
        end

        # Where one body calls each selector, and reads each local.
        class Uses
          def initialize(body)
            @calls = Hash.new(0)
            @looped = Set.new.compare_by_identity
            @last_reads = {}
            @given = Hash.new { |given, owner| given[owner] = Set.new }
            visit(body, false)
          end

          def repeated?(call) = @calls[call.name] > 1 || @looped.include?(call)

          def read_after?(name, offset) = @last_reads.fetch(name, -1) >= offset

          # The locals the calls and attribute writes on the local `owner` read beside it.
          def given_to(owner) = @given.fetch(owner) { Set.new }

          private

          def visit(node, looped)
            looped ||= REPEATED.any? { |klass| node.is_a?(klass) }
            case node
            when Prism::CallNode
              @calls[node.name] += 1
              @looped << node if looped
            when Prism::LocalVariableReadNode
              @last_reads[node.name] = [@last_reads.fetch(node.name, -1), node.location.start_offset].max
            end
            @calls[node.read_name] += 1 if node.respond_to?(:read_name)
            note_given(node)
            node.rigor_each_child { |child| visit(child, looped) }
          end

          def note_given(node)
            return unless node.respond_to?(:receiver)

            owner = RemoverHolderScan.unparenthesised(node.receiver)
            RemoverHolderScan.every_read(node, @given[owner.name]) if owner.is_a?(Prism::LocalVariableReadNode)
          end
        end
        private_constant :Uses
      end
    end
  end
end
