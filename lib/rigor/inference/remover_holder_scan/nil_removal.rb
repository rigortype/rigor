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
      # Issue #4185 — the holders that matter to a remover that takes out only top-level `nil`s (`compact!`,
      # `delete(nil)`, a `nil?` test block). Such a remover says nothing about the members themselves, so a reader that
      # hands a *member* on (`first, = list`, `x = list.first`, `in [x]`) cannot undo it; only another holder of the
      # collection can. {RemoverHolderScan} counts any read inside a write's value or a pattern's subject, since a
      # predicate filter may narrow inside a member. This collector, in the same walk, counts a read there only when
      # the value may be, or hold, the collection:
      #
      # - the receiver of a core call whose result never is or holds its receiver ({.reads_only?}) is not held, in a
      #   write's value and in an argument alike: `n = list.size`, `r = list.map { |x| x.succ }`;
      # - a multiple assignment reads the elements of a bare local on its right (`first, = list`), of an Array only:
      #   Ruby hands any other object on whole;
      # - a pattern holds its subject only where it binds it whole (`in al`, `in Array => al`).
      #
      # A local bound by such a value is another name for a local's object, or for a member of one, unless the value is
      # a new container ({.new_value?}) or the answer of a method no core collection has (`pa = s.pad(s.strs)`), whose
      # receiver then is no collection. The second turns on what the project and its signatures define, which the walk
      # cannot see: {Collector#foreign} keeps the selectors and {.unsafe?} asks the scope.
      module NilRemoval
        CARRIERS = %w[Array Hash Set].freeze
        HOLDING_RESULTS = %w[self self_block holds_self].freeze
        NEW_RESULTS = %w[value fresh fresh_parts].freeze
        SELF_YIELDS = %w[self].freeze
        LOCAL_BINDS = [Prism::LocalVariableWriteNode, Prism::LocalVariableOperatorWriteNode,
                       Prism::LocalVariableOrWriteNode, Prism::LocalVariableAndWriteNode].freeze
        ELEMENT_PATTERNS = [Prism::ArrayPatternNode, Prism::FindPatternNode, Prism::HashPatternNode].freeze
        REST_TARGETS = [Prism::SplatNode, Prism::AssocSplatNode].freeze
        # ADR-129 WD1 — as {RemoverHolderScan}'s own memo: a pure function of the body and its frame's parameters.
        CACHE = TypingState.memo(
          :nil_removal_holders,
          run_scoped: true, audit: "nil removal holders",
          reason: "keyed by the body node; the holders are a pure function of the body"
        )
        private_constant :CARRIERS, :HOLDING_RESULTS, :NEW_RESULTS, :SELF_YIELDS, :LOCAL_BINDS, :ELEMENT_PATTERNS,
                         :REST_TARGETS, :CACHE

        module_function

        # Whether another holder of the collection the local `name` holds, now of type `type`, may write it somewhere
        # in the body `scope` runs. A scope with no known body answers true.
        def unsafe?(scope, name, type)
          frame = scope.match_frame
          body = frame&.body
          return true if body.nil?

          holders = memoised(body, frame.parameters)
          return true if holders.equal?(ALL) || holders.names.include?(name)
          return true if holders.destructured.include?(name) && !array?(type)

          holders.foreign.fetch(name, NO_ARGUMENTS).any? { |selector| !foreign?(scope, selector) }
        end

        def memoised(body, parameters)
          scan = -> { RemoverHolderScan.unsafe_names(body, parameters, Collector.new) }
          return scan.call if MemoAudit.enabled? && MemoAudit.suspended?

          table = TypingState.current.weak_key_map(CACHE)
          stored = table[body]
          return table[body] = MemoAudit.key_audit("nil removal holders", &scan) if stored.nil?

          MemoAudit.check("nil removal holders", stored, body, &scan)
        end

        def array?(type)
          case type
          when Type::Tuple then true
          when Type::Nominal then type.class_name == "Array"
          when Type::Difference then array?(type.base)
          when Type::Union then type.members.all? { |member| array?(member) }
          else false
          end
        end

        # Whether no core collection answers `selector`, as Ruby, a loaded signature or the project defines them.
        def foreign?(scope, selector)
          CARRIERS.all? { |class_name| UnmodelledUse.unknown_method?(class_name, selector, scope) }
        end

        # The object-effects rows a core collection answers `call` with.
        def rows(call) = CARRIERS.filter_map { |class_name| Effects::ObjectEffects.row(class_name, call.name) }

        # Whether `call` on a core collection only reads it: the result is neither the receiver nor a holder of it,
        # and the block is not handed it. An Enumerator holds it, so the block form is the one that qualifies.
        def reads_only?(call, rows = rows(call))
          holding = ConstructionEscape.given_block?(call) ? HOLDING_RESULTS - ["holds_self"] : HOLDING_RESULTS
          rows.any? && rows.all? do |row|
            row.values("receiver") == ["reads"] && !row.values("result").intersect?(holding) &&
              row.values("result").any? && !row.values("yields").intersect?(SELF_YIELDS) &&
              row.values("rebinds_self").none?
          end
        end

        # Whether `call` on a core collection answers a new object, whatever members it shares.
        def new_value?(call, rows = rows(call))
          reads_only?(call, rows) &&
            rows.all? { |row| (row.values("result") - NEW_RESULTS - ["holds_self"]).empty? }
        end

        # Whether `pattern` binds the value it matches whole. A local under an array, find or hash pattern binds a part.
        def binds_whole?(pattern)
          return true if pattern.is_a?(Prism::LocalVariableTargetNode)
          return false if ELEMENT_PATTERNS.any? { |klass| pattern.is_a?(klass) }

          pattern.rigor_each_child { |child| return true if binds_whole?(child) }
          false
        end

        # The locals targets bind to the value or a part of it. A splat binds a new Array or Hash.
        def part_targets(node, names)
          return if REST_TARGETS.any? { |klass| node.is_a?(klass) }

          names << node.name if node.is_a?(Prism::LocalVariableTargetNode)
          node.rigor_each_child { |child| part_targets(child, names) }
        end

        # The {RemoverHolderScan} collector ({RemoverHolderScan.precise?}).
        class Collector
          # `names`: the locals another holder may write; `destructured`: the right-hand locals of a multiple
          # assignment, held unless an Array; `foreign`: per local, the selectors whose answer it is bound to on the
          # premise that no collection has them.
          attr_reader :names, :destructured, :foreign

          def initialize
            @names = Set.new
            @destructured = Set.new
            @foreign = {}
          end

          def <<(name)
            @names << name
            self
          end

          def freeze
            [@names, @destructured, @foreign].each(&:freeze)
            super
          end

          # Every local read inside `node` but the receiver of a call that only reads it.
          def value_held(node)
            return if node.nil?

            self << node.name if node.is_a?(Prism::LocalVariableReadNode)
            skipped = node.receiver if node.is_a?(Prism::CallNode) && local_read?(node.receiver) &&
                                       NilRemoval.reads_only?(node)
            node.rigor_each_child { |child| value_held(child) unless child.equal?(skipped) }
          end

          def value_written(node)
            value_held(node.value)
            bind([node.name], node.value) if LOCAL_BINDS.any? { |klass| node.is_a?(klass) }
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

          def bind_parts(value, targets)
            locals = []
            targets.each { |target| NilRemoval.part_targets(target, locals) if target }
            bind(locals, value, parts: true) unless locals.empty?
          end

          def bind(locals, value, parts: false)
            return if !parts && RemoverHolderScan.fresh_value?(value)

            selectors = Set.new
            return @names.merge(locals) if reaches_local?(value, selectors, parts:)
            return if selectors.empty?

            locals.each { |local| (@foreign[local] ||= Set.new).merge(selectors) }
          end

          # Whether `node`'s value may be a local's object, a member of one (with `parts`, also a member of a new
          # container), or anything else that reads a local. `selectors` gains the methods it is assumed no
          # collection has.
          def reaches_local?(node, selectors, parts: false)
            node = RemoverHolderScan.unparenthesised(node)
            return true if local_read?(node)
            return call_reaches_local?(node, selectors, parts:) if node.is_a?(Prism::CallNode)

            any_child_reaches?(node, selectors)
          end

          def call_reaches_local?(call, selectors, parts:)
            rows = NilRemoval.rows(call)
            return false if !parts && NilRemoval.new_value?(call, rows)
            return any_child_reaches?(call, selectors) if call.receiver.nil? || rows.any?

            reached = any_child_reaches?(call, selectors, except: call.receiver)
            # The selector matters only where the receiver reads a local at all.
            selectors << call.name if reaches_local?(call.receiver, Set.new)
            reached
          end

          def any_child_reaches?(node, selectors, except: nil)
            node.rigor_each_child do |child|
              return true if !child.equal?(except) && reaches_local?(child, selectors)
            end
            false
          end
        end
      end
    end
  end
end
