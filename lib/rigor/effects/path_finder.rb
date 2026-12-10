# frozen_string_literal: true

require_relative "effect_table"
require_relative "origin"

module Rigor
  module Effects
    # "Why does this entry point reach `io.network.http`?" — the shortest edge path from a method to the
    # origin that introduced a label (ADR-103 WD7; design note § 9.4, "the review feature that pays for
    # the fixpoint").
    #
    #   OrdersController#create → OrderService#place → PaymentGateway#charge → Net::HTTP.get [io.network.http]
    #
    # A breadth-first walk over the {EffectTable}'s resolved edges, so the answer is a *shortest* path
    # rather than whichever one a depth-first walk stumbled into first — a reviewer wants the tightest
    # explanation available. Ties break on sorted key order, so two runs explain a change identically.
    #
    # The path ends at the **origin**, not at the last method: the catalogue row or language construct
    # that actually coloured the label is what the reviewer is looking for, and the method that owns it
    # is the hop before.
    module PathFinder
      # One explanation.
      #
      # `chain` are the project method keys walked, entry point first; `origin` is the callee key or
      # construct name that introduced the label, or nil when no method on the path proves it directly
      # (which happens only when the table is inconsistent, and is rendered as the method chain alone).
      class Path < Data.define(:symbol, :label, :chain, :origin, :origin_source)
        # The rendering the text form prints and the JSON payload carries as `path`.
        def to_a
          origin.nil? ? chain : chain + [origin]
        end

        def to_s
          "#{to_a.join(' → ')} [#{label}]"
        end
      end

      module_function

      # The shortest path from `symbol` to a direct origin of `label`, or nil when the table proves the
      # label nowhere reachable from it.
      def shortest(table, symbol:, label:)
        entry = table[symbol]
        return nil if entry.nil?

        walk(table, symbol, label) || memo_walk(table, symbol, label)
      end

      # Every label of `symbol`'s transitive summary, explained. Sorted by label, so the output is stable.
      def explain_all(table, symbol:)
        entry = table[symbol]
        return [] if entry.nil?

        entry.proven.to_a.filter_map { |label| shortest(table, symbol: symbol, label: label) }
      end

      # #409 — a `writes-this` the propagator converted from `writes-this.memo` (a memo write beside a mutation of
      # a receiver of unknown owner) has no direct origin under its own spelling; when nothing else explains it,
      # the memo write that was converted does.
      def memo_walk(table, start, label)
        return nil unless label == SELF_MUTATION

        path = walk(table, start, MEMO_MUTATION)
        path && Path.new(symbol: path.symbol, label: label, chain: path.chain, origin: path.origin,
                         origin_source: path.origin_source)
      end

      def walk(table, start, label)
        queue = [[start]]
        seen = { start => true }
        until queue.empty?
          trail = queue.shift
          entry = table[trail.last]
          next if entry.nil?

          origin = direct_origin(entry, label, constructed: constructor_hop?(trail, label))
          if origin
            return Path.new(symbol: start, label: label, chain: trail.freeze,
                            origin: origin.name, origin_source: origin.source)
          end

          entry.edges.each do |callee|
            next unless seen[callee].nil?

            seen[callee] = true
            queue << (trail + [callee])
          end
        end
        nil
      end

      # Which origin of this method's own summary carries the label. Sorted by rendering, so a method
      # coloured by two rows explains through the same one every time.
      #
      # #409 — past a constructor hop an `#initialize`'s own ivar assignment is not what carries `writes-this` to
      # the caller (the propagator localizes it), so the explanation looks past it for what blocked the
      # localization: a receiver mutation, or the call on another receiver further down.
      def direct_origin(entry, label, constructed: false)
        entry.direct.bundles.find do |origin, labels|
          labels.include?(label) && !(constructed && ivar_assignment?(origin))
        end&.first
      end

      def ivar_assignment?(origin) = origin.source == Origin::CONSTRUCT && origin.name == IVAR_ASSIGNMENT

      IVAR_ASSIGNMENT = "ivar-write"
      SELF_MUTATION = "writes-this"
      MEMO_MUTATION = "writes-this.memo"
      INITIALIZE_SUFFIX = "#initialize"
      private_constant :IVAR_ASSIGNMENT, :SELF_MUTATION, :MEMO_MUTATION, :INITIALIZE_SUFFIX

      # A hop into `#initialize` from a method that is not one is a `Const.new` edge; from another `#initialize`
      # it is a `super`, whose receiver is the same object.
      def constructor_hop?(trail, label)
        label == SELF_MUTATION && trail.size >= 2 && trail.last.end_with?(INITIALIZE_SUFFIX) &&
          !trail[-2].end_with?(INITIALIZE_SUFFIX)
      end

      private_class_method :walk, :memo_walk, :direct_origin, :constructor_hop?, :ivar_assignment?
    end
  end
end
