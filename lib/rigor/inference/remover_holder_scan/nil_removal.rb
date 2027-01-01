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
      # A local bound to a value that reads any local is held too, since it may be another name for a collection that
      # local reaches, or for a member of one. Two whole values are exempt, and no part taken from one (a multiple
      # assignment, a pattern) is:
      #
      # - a new container, judged by the outermost call alone ({.new_value?}) or {RemoverHolderScan.fresh_value?}:
      #   `b = a.map { |x| x }`, where `rows.select { … }.first` is a member of `rows`;
      # - the answer of a method no core collection has, called on a local nothing else can reach it through
      #   ({SoleAnswer}): `pa = s.pad(s.strs)`. What the project and its signatures define is for the scope to say, so
      #   {Holders#foreign} keeps the selectors and {.unsafe?} asks it.
      module NilRemoval
        CARRIERS = %w[Array Hash Set].freeze
        HOLDING_RESULTS = %w[self self_block holds_self].freeze
        NEW_RESULTS = %w[value fresh fresh_parts].freeze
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
        # `names`: the locals another holder may write; `destructured`: the right-hand locals of a multiple assignment,
        # held unless an Array; `foreign`: per local, the selectors whose answer it is bound to on the premise that no
        # collection has them.
        Holders = Data.define(:names, :destructured, :foreign)
        private_constant :CARRIERS, :HOLDING_RESULTS, :NEW_RESULTS, :LOCAL_BINDS, :ELEMENT_PATTERNS, :REST_TARGETS,
                         :CACHE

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
          scan = -> { holders(body, parameters) }
          return scan.call if MemoAudit.enabled? && MemoAudit.suspended?

          table = TypingState.current.weak_key_map(CACHE)
          stored = table[body]
          return table[body] = MemoAudit.key_audit("nil removal holders", &scan) if stored.nil?

          MemoAudit.check("nil removal holders", stored, body, &scan)
        end

        def holders(body, parameters)
          collected = RemoverHolderScan.unsafe_names(body, parameters, Collector.new)
          return collected if collected.equal?(ALL)

          sole = SoleAnswer.among(collected, body)
          names = collected.names | (collected.answers - sole).map(&:local)
          foreign = sole.group_by(&:local).transform_values { |bindings| bindings.map { |binding| binding.call.name } }
          Holders.new(names:, destructured: collected.destructured, foreign:)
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

        # Whether `call` on a core collection only reads it: the result is neither the receiver nor a holder of it. An
        # Enumerator holds it (`a.enum_for(:map!)` writes it), so the block form is the one that qualifies. A call that
        # hands the receiver to its block is a reflective one, which the walk counts itself.
        def reads_only?(call, rows = rows(call))
          holding = ConstructionEscape.given_block?(call) ? HOLDING_RESULTS - ["holds_self"] : HOLDING_RESULTS
          rows.any? && rows.all? do |row|
            row.values("receiver") == ["reads"] && row.values("result").any? &&
              !row.values("result").intersect?(holding)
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
          # `names` and `destructured` as in {Holders}; `captured`: the locals the walk itself counts (a deferred
          # closure, a reflective call, a bare `super`); `handed`: those a value or an
          # argument hands on whole; `answers`: the bindings {SoleAnswer} judges; `links`: for each
          # binding that reads a local, the locals it binds and those it reads.
          attr_reader :names, :destructured, :captured, :handed, :answers, :links

          def initialize
            @names = Set.new
            @destructured = Set.new
            @captured = Set.new
            @handed = Set.new
            @answers = []
            @links = []
          end

          def <<(name)
            @names << name
            @captured << name
            self
          end

          def freeze
            [@names, @destructured, @captured, @handed, @answers, @links].each(&:freeze)
            super
          end

          # Every local read inside `node` but the receiver of a call that only reads it.
          def value_held(node)
            return if node.nil?
            return hand_on(node.name) if node.is_a?(Prism::LocalVariableReadNode)

            receiver = node.receiver if node.is_a?(Prism::CallNode)
            receiver = nil unless receiver.is_a?(Prism::LocalVariableReadNode)
            @names << receiver.name if receiver && !NilRemoval.reads_only?(node)
            node.rigor_each_child { |child| value_held(child) unless child.equal?(receiver) }
          end

          def value_written(node)
            value_held(node.value)
            return if LOCAL_BINDS.none? { |klass| node.is_a?(klass) } || link([node.name], node.value).empty?

            value = RemoverHolderScan.unparenthesised(node.value)
            return if RemoverHolderScan.fresh_value?(value)
            return if value.is_a?(Prism::CallNode) && NilRemoval.new_value?(value)

            answer = SoleAnswer.binding_of(node.name, value, node.location.end_offset)
            answer ? @answers << answer : @names << node.name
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

          # The local itself goes to another holder, not what a call on it answers.
          def hand_on(name)
            @names << name
            @handed << name
          end

          def local_read?(node) = node.is_a?(Prism::LocalVariableReadNode)

          def bind_parts(value, targets)
            locals = []
            targets.each { |target| NilRemoval.part_targets(target, locals) if target }
            @names.merge(locals) if link(locals, value).any?
          end

          # Records that a binding ties `locals` to the locals `value` reads, and answers those.
          def link(locals, value)
            read = Set.new
            RemoverHolderScan.every_read(value, read) unless locals.empty?
            @links << [locals.to_set, read] if read.any?
            read
          end
        end
      end
    end
  end
end
