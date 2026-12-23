# frozen_string_literal: true

require "prism"

require_relative "receiver_classes"
require_relative "receiver_reads"
require_relative "lookups"

module Rigor
  module References
    # ADR-136 WD3 — the typed verdict of a call-shaped row and of a `super` row, as `[verdict, targets, reason]`.
    #
    # A call's lookups from RT combine in this order:
    #
    # 1. lookups that land both inside and outside the family: `site.split-receiver`;
    # 2. a lookup whose set does not stand: its reason ({Lookups});
    # 3. a lookup that finds no definer: `site.forwarding-receiver` where a `method_missing` may forward, else
    #    `site.unresolved-class` (a `super`: `site.forwarding-super`);
    # 4. every lookup in the family: `bound`; every one outside: `foreign`.
    #
    # Before the lookups, a receiver the types cannot stand behind is unresolved, whatever it would land on: an
    # unknown `self` (an opaque block, the top level), a `Dynamic` or `top` member, a lower-bound type, a plugin's
    # answer, a local a loop or block of the same `def` writes. After them a typed verdict is unresolved where the
    # family cannot hold it: a compound write whose other half is another name (`site.paired-accessor`), an open
    # module outside the family that defines the name, a module of the family with an open includer set (for
    # `foreign`), or a family the computation cut.
    class VerdictRules
      UNCLASSIFIED = [:unresolved, [].freeze, "mention.unclassified"].freeze
      private_constant :UNCLASSIFIED

      def initialize(ledger:, family:, ancestry:, lookups:, interceptors:)
        @ledger = ledger
        @family = family
        @ancestry = ancestry
        @lookups = lookups
        @interceptors = interceptors
        @name = family.name
        @reads = ReceiverReads.new(name: @name, scope: ledger.scope, ancestry: ancestry)
      end

      def call_verdict(row)
        reason, landings = call_landings(row)
        return unresolved(reason) if reason

        finish(combine(landings, :call), compound: row.shape == :compound_write)
      end

      # The lookups of a call row from RT, as `[side, Landing]` pairs (`[nil, pairs]`), or `[reason]` for a row whose
      # receiver the verdict cannot stand on.
      def call_landings(row)
        call = @ledger.file(row.path)[1].calls[row.range.begin]
        return ["mention.unclassified"] if call.nil?

        index = @ledger.index(row.path)
        return ["world.incomplete"] if index.nil?

        scope = index[call.node]
        return ["site.unresolved-class"] if scope.nil?

        reason, sides = receiver(row, call, index, scope)
        return [reason] if reason

        [nil, sides.map { |side| [side, @reads.reachable(@lookups.landing(*side), side, call.node, scope)] }]
      end

      # {#call_landings} for a call on an exact receiver of `owner`'s `side`, with no call node to read.
      def definer_landings(owner, side)
        reason, sides = receiver_sides([[owner, side]], false, nil, nil)
        return [reason] if reason

        [nil, sides.map { |found| [found, @lookups.landing(*found)] }]
      end

      # Why a lookup that is not one definer has none to stand on, for a reader that needs one.
      def landing_reason(side, landing)
        case landing.kind
        when :unsure then landing.reason
        when :absent then absent_reason(side, :call)
        else "external.declares"
        end
      end

      def super_verdict(row)
        site = @ledger.file(row.path)[1].supers[row.range.begin]
        return UNCLASSIFIED if site.nil?
        return unresolved("site.unknown-self") if site.in_block

        owner, sides = @ledger.owner_of(row.path, site.def)
        return unresolved(@ledger.fold_read?(row.path) ? "definer.unowned" : "definer.outside-analysis") if owner.nil?

        landings = sides.flat_map { |side| super_landings(owner, side) }
        finish(combine(landings, :super), compound: false)
      end

      private

      def unresolved(reason, targets = []) = [:unresolved, targets, reason]

      # `[reason, nil]` for a receiver the verdict cannot stand on, else `[nil, sides]`: RT, each receiver side with
      # its project descendants.
      def receiver(row, call, index, scope)
        receiver = call.node.receiver
        implicit = receiver.nil? || receiver.is_a?(Prism::SelfNode)
        type = receiver_type(call, implicit, index, scope)
        return ["site.unknown-self"] if type.nil?

        classes = ReceiverClasses.of(type)
        reason = downgrade(classes, call, scope)
        return [reason] if reason
        return ["site.lower-bound-receiver"] if !implicit && @reads.overridable?(receiver, frame(call, index, scope))

        classes = classes.reject { |owner, side| owner == "NilClass" && side == :instance } if safe_nil?(call.node)
        receiver_sides(classes, implicit, row, call)
      end

      # Where the call's receiver is read: its locals' holder, `self`'s sides and the file's index.
      def frame(call, index, scope)
        sides = scope.self_type && ReceiverClasses.of(scope.self_type)
        ValueSources::Frame.new(root: call.frame, sides: sides.is_a?(Array) ? sides : nil, index: index, scope: scope)
      end

      # The receiver's type, or nil where `self` is unknown and the receiver reads it: an implicit or explicit `self`,
      # or a chain that starts at one, at the top level or in a block whose `self` the engine does not model. The
      # top-level test is a guard: the engine types no `main`, so `self_type` is nil there today.
      def receiver_type(call, implicit, index, scope)
        receiver = call.node.receiver
        return nil if (implicit || self_rooted?(receiver)) && (call.top_level || unknown_self?(scope))

        implicit ? scope.self_type : (index[receiver] || scope).type_of(receiver)
      end

      def downgrade(classes, call, scope)
        return "site.untyped-receiver" if classes == ReceiverClasses::UNTYPED
        return "site.lower-bound-receiver" if lower_bound?(call.node, scope)
        return "site.plugin-answered" if plugin_answered?(call.node, scope)
        return "site.fragile-flow" if call.fragile

        "site.unresolved-class" if classes == ReceiverClasses::UNRESOLVED
      end

      def receiver_sides(classes, implicit, row, call)
        sides = []
        classes.each do |owner, side|
          if side == :instance && @ancestry.module?(owner)
            return [implicit ? "site.open-mixin-self" : "surface.incomplete-hierarchy"] if @ancestry.open?(owner)

            sides.concat(@ancestry.descendants(owner, :instance))
            sides << [owner, :singleton] if implicit && module_function?(row, call, owner)
          else
            sides << [owner, side]
            sides.concat(@ancestry.descendants(owner, side))
          end
        end
        sides.empty? ? ["site.unresolved-class"] : [nil, sides.uniq]
      end

      # A self call in a `def` of `owner` that `module_function` covers also runs with the module as `self`.
      def module_function?(row, call, owner)
        return false if call.def.nil?

        def_owner, def_sides = @ledger.owner_of(row.path, call.def)
        def_owner == owner && def_sides.include?(:singleton)
      end

      # Whether a receiver chain starts at `self`: an explicit `self`, a call with no receiver, or an instance variable
      # (`self`'s state).
      def self_rooted?(node)
        node = node.receiver while node.is_a?(Prism::CallNode) && node.receiver
        node.is_a?(Prism::SelfNode) || node.is_a?(Prism::InstanceVariableReadNode) ||
          (node.is_a?(Prism::CallNode) && node.receiver.nil?)
      end

      def unknown_self?(scope) = scope.opaque_block_self? || scope.walked_block_self_unknown?

      # `x&.n` skips the call on nil, so `NilClass` does not stand for a lookup.
      def safe_nil?(node) = node.respond_to?(:safe_navigation?) && node.safe_navigation?

      def lower_bound?(node, scope)
        !node.receiver.nil? && Analysis::CheckRules::ReceiverPredicates.inferred_param_receiver?(node, scope)
      end

      # Typing the call records whether a plugin's `dynamic_return` answered it.
      def plugin_answered?(node, scope)
        return false unless node.is_a?(Prism::CallNode)

        scope.type_of(node)
        scope.plugin_typed_call?(node)
      end

      def super_landings(owner, side)
        own = @lookups.landing(owner, side)
        return [[[owner, side], own]] if own.kind == :unsure

        if side == :instance && @ancestry.module?(owner)
          return [[[owner, side], unsure("site.open-mixin-self")]] if @ancestry.open?(owner)

          includers = @ancestry.descendants(owner, :instance)
          return [[[owner, side], unsure("site.unresolved-class")]] if includers.empty?

          includers.map { |found| [found, past(*found, owner, :instance)] }
        else
          [[[owner, side], past(owner, side, owner, side)]]
        end
      end

      # The landing of `super` from `definer`'s entry on `[start, side]`'s chain: the first project entry past it
      # that records the name, where the chain stands for the name.
      def past(start, side, definer, definer_side)
        own = @lookups.landing(start, side)
        return own if own.kind == :unsure

        from = @ancestry.chain(start, side).ancestors_start(@ledger.scope, definer, definer_side)
        return unsure("surface.incomplete-hierarchy") if from.nil?

        case Inference::DefinerResolution.resolve(@ledger.scope, start, @name, side, question: :site, from: from)
        in Inference::DefinerResolution::Known(owner:) then landed(owner, side)
        in Inference::DefinerResolution::UNKNOWN then unsure("surface.incomplete-hierarchy")
        in Inference::DefinerResolution::ABSENT then Lookups::Landing.new(kind: :absent, target: nil, reason: nil)
        end
      end

      # On a singleton chain a module entry is an extended module's instance side.
      def landed(owner, chain_side)
        side = chain_side == :singleton && !@ancestry.module?(owner) ? :singleton : :instance
        target = Reflection::SymbolId.new(owner: owner, name: @name, side: side)
        Lookups::Landing.new(kind: @family.member?(owner, side) ? :in : :out, target: target, reason: nil)
      end

      def unsure(reason) = Lookups::Landing.new(kind: :unsure, target: nil, reason: reason)

      def combine(landings, kind)
        found = landings.map(&:last)
        targets = found.filter_map(&:target).uniq
        ins = found.select { |landing| landing.kind == :in }
        outs = found.select { |landing| landing.kind == :out }
        return unresolved("site.split-receiver", targets) if !ins.empty? && !outs.empty?

        unsure = found.find { |landing| landing.kind == :unsure }
        return unresolved(unsure.reason, targets) if unsure

        absent = landings.find { |_side, landing| landing.kind == :absent }
        return unresolved(absent_reason(absent.first, kind), targets) if absent

        [ins.empty? ? :foreign : :bound, targets, nil]
      end

      def absent_reason(side, kind)
        return "site.forwarding-super" if kind == :super

        @lookups.forwarding?(*side) ? "site.forwarding-receiver" : "site.unresolved-class"
      end

      def finish(verdict, compound:)
        kind, targets, = verdict
        return verdict if kind == :unresolved
        return unresolved("site.paired-accessor", targets) if compound && kind == :bound
        return unresolved("surface.incomplete-hierarchy", targets) if blocked?(kind)

        verdict
      end

      # The family-level conditions a typed verdict needs (WD3): no open module outside the family defines the name,
      # the computation was not cut, and, for `foreign`, no module of the family has an open includer set.
      def blocked?(kind)
        !@interceptors.empty? || @family.truncated || (kind == :foreign && !@family.open_members.empty?)
      end
    end
  end
end
