# frozen_string_literal: true

require "prism"

require_relative "../../type"
require_relative "../../typing_state"
require_relative "../../source/node_children"
require_relative "../../memo_audit"
require_relative "../../effects/object_effects"

module Rigor
  module Inference
    module RemoverHolderScan
      # Issue #4185 — what a remover that takes out only top-level `nil`s (`compact!`, `delete(nil)`, a `nil?` test
      # block) may say of the local it runs on. Such a remover says nothing about the members, so only another holder
      # of the collection itself can undo it, and three answers are left:
      #
      # - the local is *held* ({.held?}): this body hands the collection on. The remover says nothing, as for every
      #   other filter. {RemoverHolderScan} counts any read inside a write's value or a pattern's subject; here the
      #   receiver of a core call that answers neither its receiver nor a holder of it (`n = list.size`), an Array a
      #   multiple assignment takes apart and the subject of a pattern that binds only parts of it do not count;
      # - the local *owns* the collection ({.owned?}): every write binds it to a literal, a core constructor's answer,
      #   or a new container a core collection's method answers. A parameter, which no write binds, counts as it does
      #   for the other filters. The `nil` is gone;
      # - anything else (`box.items`, `take(list)`, `@rows`) may have another name this body does not show, so the
      #   element is left gradual ({RemoverNarrowing.narrow}).
      module NilRemoval
        CARRIERS = %w[Array Hash Set].freeze
        HOLDING_RESULTS = %w[self self_block holds_self].freeze
        NEW_RESULTS = %w[fresh fresh_parts holds_self].freeze
        LOCAL_BINDS = [Prism::LocalVariableWriteNode, Prism::LocalVariableOrWriteNode,
                       Prism::LocalVariableAndWriteNode].freeze
        ELEMENT_PATTERNS = [Prism::ArrayPatternNode, Prism::FindPatternNode, Prism::HashPatternNode].freeze
        # ADR-129 WD1 — as {RemoverHolderScan}'s own memo: a pure function of the body and its frame's parameters.
        CACHE = TypingState.memo(
          :nil_removal_holders,
          run_scoped: true, audit: "nil removal holders",
          reason: "keyed by the body node; the holders are a pure function of the body"
        )
        private_constant :CARRIERS, :HOLDING_RESULTS, :NEW_RESULTS, :LOCAL_BINDS, :ELEMENT_PATTERNS, :CACHE

        module_function

        # Whether the body `scope` runs hands on the collection the local `name` holds, now of type `type`. A scope with
        # no known body answers true.
        def held?(scope, name, type)
          holders = holders(scope)
          return true if holders.nil? || holders.names.include?(name)

          holders.destructured.include?(name) && !array?(type)
        end

        def owned?(scope, name)
          holders = holders(scope)
          return false if holders.shared.include?(name)
          return true if scope.construction_fact?(name, :own_container)
          return false if holders.unproven.include?(name)

          holders.literal.include?(name) || !RemoverHolderScan.unsafe_receiver?(scope, name)
        end

        # Whether the write `node` binds a local some remover here runs on to a new container: the call is Ruby's own,
        # on a receiver typed as a core collection (a `Data` member may be named `values`).
        def own_answer?(node, type, scope)
          call = RemoverHolderScan.unparenthesised(node.value)
          return false unless call.is_a?(Prism::CallNode) && call.receiver && new_container?(call)
          return false unless RemoverNarrowing.carriers?(type) && holders(scope)&.removed&.include?(node.name)

          RemoverNarrowing.core_call?(scope.type_of(call.receiver), call.name, scope)
        end

        # The {Collector} of the body `scope` runs, or nil when there is none or it reaches its locals reflectively.
        def holders(scope)
          frame = scope.match_frame
          body = frame&.body
          return nil if body.nil?

          scan = -> { RemoverHolderScan.unsafe_names(body, frame.parameters, Collector.new(body)) }
          found = memoised(body, scan)
          found.equal?(ALL) ? nil : found
        end

        def memoised(body, scan)
          return scan.call if MemoAudit.enabled? && MemoAudit.suspended?

          table = TypingState.current.weak_key_map(CACHE)
          stored = table[body]
          return table[body] = MemoAudit.key_audit("nil removal holders", &scan) if stored.nil?

          MemoAudit.check("nil removal holders", stored, body, &scan)
        end

        def array?(type)
          RemoverNarrowing.members_of(type).all? { |member| RemoverNarrowing.carrier_name(member) == "Array" }
        end

        # The object-effects rows a core collection answers `call` with.
        def rows(call) = CARRIERS.filter_map { |class_name| Effects::ObjectEffects.row(class_name, call.name) }

        # Whether no core collection answers `call` with itself or a holder of itself. An Enumerator holds its receiver
        # (`a.enum_for(:map!)` writes it), so the block form is the one that qualifies.
        def keeps_receiver?(call)
          holding = ConstructionEscape.given_block?(call) ? HOLDING_RESULTS - ["holds_self"] : HOLDING_RESULTS
          rows = rows(call)
          rows.empty? || rows.any? { |row| row.values("result").empty? || row.values("result").intersect?(holding) }
        end

        # Whether `call` on a core collection answers a new one, whatever members it shares.
        def new_container?(call)
          !keeps_receiver?(call) && rows(call).all? { |row| (row.values("result") - NEW_RESULTS).empty? }
        end

        # Whether `pattern` binds the value it matches whole. A local under an array, find or hash pattern binds a part.
        def binds_whole?(pattern)
          return true if pattern.is_a?(Prism::LocalVariableTargetNode)
          return false if ELEMENT_PATTERNS.any? { |klass| pattern.is_a?(klass) }

          pattern.rigor_each_child { |child| return true if binds_whole?(child) }
          false
        end

        # The branches `value` is one of, itself when it selects nothing.
        def results(value)
          value = RemoverHolderScan.unparenthesised(value)
          branches = AliasMutationFloor.selection_branches(value) unless value.nil?
          branches ? branches.flat_map { |branch| results(branch) } : [value]
        end

        def literal?(value)
          value.nil? || value.is_a?(Prism::NilNode) || RemoverHolderScan.fresh_value?(value)
        end

        # The {RemoverHolderScan} collector ({RemoverHolderScan.precise?}).
        class Collector
          # `names`: the held locals; `destructured`: the right-hand locals of a multiple assignment, held unless an
          # Array, since Ruby hands any other object on whole; `literal` and `unproven`: the locals some write binds to
          # a literal, and to a value that may have another name; `shared`: the locals written inside another value
          # (`@rows = a = []`); `removed`: the locals a `nil` remover runs on.
          attr_reader :names, :destructured, :literal, :unproven, :shared, :removed

          def initialize(body)
            @names = Set.new
            @destructured = Set.new
            @literal = Set.new
            @unproven = Set.new
            @shared = Set.new
            @removed = Set.new
            note_removed(body)
          end

          def <<(name)
            @names << name
            self
          end

          def freeze
            [@names, @destructured, @literal, @unproven, @shared, @removed].each(&:freeze)
            super
          end

          # Every local read inside `node` but the receiver of a call that does not keep it.
          def value_held(node)
            return if node.nil?

            @names << node.name if node.is_a?(Prism::LocalVariableReadNode)
            @shared << node.name if LOCAL_BINDS.any? { |klass| node.is_a?(klass) }
            skipped = node.receiver if node.is_a?(Prism::CallNode) && local_read?(node.receiver) &&
                                       !NilRemoval.keeps_receiver?(node)
            node.rigor_each_child { |child| value_held(child) unless child.equal?(skipped) }
          end

          def value_written(node)
            value_held(node.value)
            return if LOCAL_BINDS.none? { |klass| node.is_a?(klass) }

            NilRemoval.results(node.value).each { |result| bind(node.name, result) }
          end

          def value_bound(value, targets)
            read = RemoverHolderScan.unparenthesised(value)
            local_read?(read) ? @destructured << read.name : value_held(value)
            bind_parts(value, targets)
          end

          def value_matched(subject, patterns)
            bare = local_read?(RemoverHolderScan.unparenthesised(subject))
            value_held(subject) unless bare && patterns.none? { |pattern| NilRemoval.binds_whole?(pattern) }
            bind_parts(subject, patterns)
          end

          private

          def local_read?(node) = node.is_a?(Prism::LocalVariableReadNode)

          def note_removed(node)
            if node.is_a?(Prism::CallNode) && RemoverNarrowing.candidate?(node) && RemoverNarrowing.nil_remover?(node)
              @removed << node.receiver.name
            end
            node.rigor_each_child { |child| note_removed(child) }
          end

          # A call's answer may have another name; any other value that reads a local is taken for that local's own.
          def bind(name, result)
            if NilRemoval.literal?(result) then @literal << name
            elsif result.is_a?(Prism::CallNode) then @unproven << name
            else bind_part(name, result)
            end
          end

          def bind_part(name, value)
            (RemoverHolderScan.every_read(value, Set.new) ? @names : @unproven) << name
          end

          def bind_parts(value, targets)
            locals = Set.new
            RemoverHolderScan.local_targets(targets, locals)
            locals.each { |name| bind_part(name, value) }
          end
        end
      end
    end
  end
end
