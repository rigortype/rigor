# frozen_string_literal: true

require "prism"

module Rigor
  module Source
    # Issue #992 — the positional-argument envelope of a `Prism::DefNode`, and the ONE place a `def` nobody
    # declared is turned into something `call.wrong-arity` can check a call against.
    #
    # Both undeclared lanes read it. A method known only to the discovery walk has no other shape, and a
    # method `rigor-rbs-inline` synthesized a fully defaulted skeleton for (`%a{rigor:v1:inferred-signature}`)
    # is sent here too rather than having its synthesized member's arity read, so a `def` can never be
    # judged by two parsers of its parameter list that disagree.
    #
    # An envelope is plain frozen data, `[min, max, required_keywords]`, because it rides the ADR-85 seed
    # bundle through `Marshal`: `max` is nil when a rest or `...` parameter leaves it unbounded, and
    # `required_keywords` is true when the def takes a required keyword — a call that passes positionals
    # only then fails on the missing keyword whatever its count, which is a different diagnostic than the
    # one this envelope backs, so the rule declines on it the way `WrongArity.compute_arity_envelope` declines an RBS
    # function with required keywords.
    #
    # Issue #4193 — a `def` whose parameter list ends in `&nil` (Ruby 4.1: the method accepts no block) appends
    # {NO_BLOCK} as a fourth element, which `call.block-not-accepted` reads through {.no_block?}. Every other
    # envelope keeps three elements, so the envelope of a `def` without `&nil` is what it was before the marker
    # existed. Two definitions of one name in one class that differ only in `&nil` are unequal and merge to
    # {OPAQUE}: neither rule may then say which one a call reaches. Across classes `call.wrong-arity` compares
    # {.positional} envelopes, so a subclass or mixin that differs only in `&nil` still agrees on the count.
    #
    # {OPAQUE} is the value every other contribution to a name records — `define_method`, `attr_*`, an alias,
    # a macro that names the method, a second `def` whose envelope differs — and it absorbs under {.merge}.
    # That makes the per-name fold a join: order-independent, idempotent, and unable to keep one of several
    # shapes silently.
    module ParameterEnvelope
      module_function

      OPAQUE = :opaque

      # The fourth element of the envelope of a `def` that declares `&nil`.
      NO_BLOCK = :no_block

      # The envelope of `def_node`'s own parameter list. A named or anonymous block parameter, and
      # keyword-optional and keyword-rest parameters, never change how many positionals the method accepts;
      # `super`, `yield` and `&block` in the body do not either, so the body is not read at all.
      def of(def_node)
        params = def_node.parameters
        return [0, 0, false].freeze if params.nil?

        required = params.requireds.size + params.posts.size
        envelope = [required, maximum(params, required), required_keywords?(params)]
        envelope << NO_BLOCK if no_block_parameter?(params.block)
        envelope.freeze
      end

      # The envelope without the {NO_BLOCK} marker: what `call.wrong-arity` compares two definitions by, so that a
      # pair that differs only in `&nil` still agrees on the count. {OPAQUE} and nil answer themselves.
      def positional(envelope)
        no_block?(envelope) ? envelope.first(3).freeze : envelope
      end

      # Whether `block` is `&nil`. Prism 1.x has no `NoBlockParameterNode` and does not parse `&nil`, so under it
      # no parameter list declares one.
      def no_block_parameter?(block)
        Prism.const_defined?(:NoBlockParameterNode, false) && block.is_a?(Prism::NoBlockParameterNode)
      end

      # True for the envelope of a `def` that declares `&nil`. False for nil and for {OPAQUE}.
      def no_block?(envelope)
        envelope.is_a?(Array) && envelope[3] == NO_BLOCK
      end

      def maximum(params, required)
        return nil if params.rest || params.keyword_rest.is_a?(Prism::ForwardingParameterNode)

        required + params.optionals.size
      end

      def required_keywords?(params)
        params.keywords.any?(Prism::RequiredKeywordParameterNode)
      end

      # The join of two contributions to one name: equal envelopes stay, anything else is {OPAQUE}.
      def merge(left, right)
        return right if left.nil?
        return left if right.nil?

        left == right ? left : OPAQUE
      end

      def opaque?(envelope) = envelope == OPAQUE

      # Folds `overlay`'s per-class entries into `base` with {.merge}, returning a new table. Both are
      # `{class name => {key => envelope}}`.
      def merge_tables(base, overlay)
        return overlay if base.nil? || base.empty?
        return base if overlay.nil? || overlay.empty?

        base.merge(overlay) { |_class, left, right| left.merge(right) { |_key, a, b| merge(a, b) } }
      end
    end
  end
end
