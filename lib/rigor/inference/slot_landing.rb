# frozen_string_literal: true

module Rigor
  module Inference
    # ADR-116 WD15 (#3487, slice G1) — where Ruby lands supplied positional values in a parameter list. A demand
    # is four integers-and-a-flag, `(required, optional, rest, post)`: the leading required positionals, the
    # optionals, whether a rest is declared, and the required positionals after it. A supply is a count of values.
    # The answers are supply indices, so a consumer keeps its own carriers and policies (optimistic marks,
    # `to_ary`, softening, the `Dynamic[top]` floor) and asks only where a value lands.
    #
    # `strict: true` is a method or a lambda called directly: too few or too many values is an arity error.
    # `strict: false` is a proc, a block that is yielded to, multiple assignment or a `for` index: missing
    # values are {ABSENT} and extra ones are dropped. Leniency is positional only; a required or unknown keyword
    # raises in both modes, and no function here answers that.
    #
    # This file takes integers, booleans and symbols and requires nothing: no type, no Prism node, no `Scope`.
    # {SlotDemand} projects a parameter list onto the integers. `spec/rigor/inference/slot_landing_oracle_spec.rb`
    # holds every function to the interpreter running the suite.
    module SlotLanding
      # A slot no supplied value lands in. A lenient demand reads it as `nil` (a required or trailing positional)
      # or as its default (an optional one).
      ABSENT = :absent

      module_function

      # Where each of `count` values lands.
      #
      # @return `[slots, rest]`, or nil on a strict arity error. `slots` holds, per positional slot in
      #   declaration order (required, optional, post), the index of the value that lands there or {ABSENT}.
      #   `rest` is the half-open range of indices the rest collects (empty when it collects none), or nil when
      #   the demand declares no rest.
      def fixed(count, required, optional, rest, post, strict:)
        mandatory = required + post
        ceiling = mandatory + optional
        return nil if strict && (count < mandatory || (!rest && count > ceiling))

        filled = filled_count(count, mandatory, ceiling, rest)
        taken = [filled - mandatory, optional].min
        slots = Array.new(ceiling) do |slot|
          index = slot_index(slot, required, optional, taken, filled - post)
          index && index < count ? index : ABSENT
        end
        [slots, rest ? ((required + taken)...(filled - post)) : nil]
      end

      # Where the values land when the supply holds between `min` and `max` of them (`max` nil for no upper
      # bound), as one answer over every count in that interval.
      #
      # It is the union of {fixed} over the counts, with one addition `fixed` cannot state: `spread_at_one`. A
      # lenient demand that auto-splats ({auto_splat?}) receiving exactly one value that is an Array lands that
      # Array's elements instead, so the consumer asks {fixed} again, leniently, with the element count.
      #
      # @return `[slots, rest, spread_at_one]`, or nil when every count in the interval is a strict arity error.
      #   `slots` holds per positional slot `[indices, absent]`: the range of indices that may land there (nil
      #   when none can; endless when `max` is nil and the slot follows a rest) and whether some count leaves it
      #   {ABSENT}. `rest` is the half-open range of indices that may land in the rest, nil without one.
      #
      # `spread_at_one` assumes the lone Array arrives without a keyword splat. An empty or `:maybe` keyword
      # splat beside a lone Array has no landing here: see {auto_splat?}.
      def range(min, max, required, optional, rest, post, strict:)
        mandatory = required + post
        ceiling = mandatory + optional
        min, max = strict_interval(min, max, mandatory, rest ? nil : ceiling) if strict
        return nil if max && min > max

        low = filled_count(min, mandatory, ceiling, rest)
        high = max.nil? && rest ? nil : filled_count(max || ceiling, mandatory, ceiling, rest)
        slots = Array.new(ceiling) do |slot|
          range_slot(slot, min, max, low, high, required, optional, post)
        end
        spread = !strict && (min..max).cover?(1) && auto_splat?(required, optional, rest, post)
        [slots, rest ? range_rest(high, required + optional, post) : nil, spread]
      end

      # Whether a block with this demand spreads a single yielded Array across its positionals. CRuby decides it
      # on the parameter list alone (`vm_callee_setup_block_arg`): a mandatory positional or more than one
      # optional, except the bare `|a|`. A lenient `|a,|` counts as declaring a rest ({SlotDemand.of_block}), so
      # it spreads. Lambdas, methods and a block yielded more or fewer than one value never spread, and neither
      # does a yield that also supplies a keyword.
      #
      # An empty or `:maybe` keyword splat (`**{}`, `**h`) beside a lone Array has no landing here. CRuby keeps
      # the spread only for a block whose parameters are all leading required ones; an optional, a rest, a
      # keyword, `**nil` or a `&blk` parameter stops it, and these integers carry neither the last two nor
      # that supply.
      def auto_splat?(required, optional, rest, post)
        mandatory = required + post
        return false unless mandatory.positive? || optional > 1

        !(mandatory == 1 && optional.zero? && !rest)
      end

      # Rule K: whether the keywords a call supplies land as one more positional value, a Hash after the others.
      # They do exactly when the callee declares no keyword. The caller adds one to the count it passes {fixed}
      # for `true`, and to the upper bound alone for `:maybe`.
      #
      # @param demand — `:none` (no keyword parameter), `:declared` (`k:`, `k: 0` or `**kw`) or `:forbidden`
      #   (`**nil`).
      # @param supply — `:present` (`k: 1`, or a `**h` known non-empty), `:absent` (none, or `**{}`) or `:maybe`
      #   (`**h`).
      # @return `true`, `false`, `:maybe`, or `:error` when `**nil` is certain to raise. `**nil` under a
      #   `:maybe` supply answers `false`: the Hash lands nowhere on the path that does not raise.
      def keyword_value_lands?(demand, supply)
        return false if supply == :absent || demand == :declared
        return supply == :present ? :error : false if demand == :forbidden

        supply == :present ? true : :maybe
      end

      # The counts of `min..max` that are no strict arity error (`cap` nil with a rest).
      def strict_interval(min, max, mandatory, cap)
        [[min, mandatory].max, cap ? [max, cap].compact.min : max]
      end

      # The count the landing arithmetic runs on: extras dropped without a rest, missing mandatory values padded.
      def filled_count(count, mandatory, ceiling, rest)
        capped = rest ? count : [count, ceiling].min
        [capped, mandatory].max
      end

      # The index slot `slot` reads, before the check that the supply reaches it; nil for an optional the supply
      # does not reach.
      def slot_index(slot, required, optional, taken, post_start)
        return slot if slot < required

        offset = slot - required
        return offset < taken ? slot : nil if offset < optional

        post_start + offset - optional
      end

      # rubocop:disable Metrics/ParameterLists
      def range_slot(slot, min, max, low, high, required, optional, post)
        # rubocop:enable Metrics/ParameterLists
        mandatory = required + post
        if slot < required + optional
          reach = slot < required ? max : high
          floor = slot < required ? min : low
          threshold = slot < required ? slot : mandatory + slot - required
          return [reach.nil? || reach > threshold ? (slot..slot) : nil, floor <= threshold]
        end

        range_post(slot - optional, min, max, low - mandatory, high && (high - mandatory))
      end

      # A trailing slot reads index `first` while the supply is short of the mandatory count, and one further
      # along for each value past it (`shift_low..shift_high`, nil for unbounded).
      def range_post(first, min, max, shift_low, shift_high)
        lands = max.nil? || max > first
        return [nil, true] unless lands

        last = shift_high && (first + shift_high)
        [last ? ((first + shift_low)..last) : ((first + shift_low)..), min <= first]
      end

      def range_rest(high, start, post)
        return (start..) if high.nil?

        start...[high - post, start].max
      end

      private_class_method :strict_interval, :filled_count, :slot_index, :range_slot, :range_post, :range_rest
    end
  end
end
