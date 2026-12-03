# frozen_string_literal: true

require "prism"

module Rigor
  module Inference
    # ADR-116 WD15 (#3487, slice G1) — the projection of a parameter list onto the integers {SlotLanding}
    # reads. Every entry answers `[required, optional, rest, post, keywords]`: the counts of leading required,
    # optional and trailing required positionals, whether a rest is declared, and the keyword demand
    # {SlotLanding.keyword_value_lands?} takes (`:none`, `:declared` or `:forbidden`).
    #
    # What is not a positional slot is not counted: a block parameter (`&b`), a block-local (`|a; b|`) and the
    # keywords. A destructuring group (`|(a, b), c|`) is one slot; what lands in it is destructured by a second,
    # lenient landing over that value's elements.
    #
    # This file names Prism and RBS and nothing of the engine. `spec/rigor/inference/slot_landing_oracle_spec.rb`
    # reads generated parameter lists through it and compares the landing with the interpreter's.
    module SlotDemand
      NO_PARAMETERS = [0, 0, false, 0, :none].freeze
      IT = [1, 0, false, 0, :none].freeze
      private_constant :NO_PARAMETERS, :IT

      module_function

      # The demand of a block's or lambda's explicit parameter list.
      #
      # A trailing comma (`|a,|`, Prism's `ImplicitRestNode`) is a rest for a proc, which drops what follows `a`
      # and so spreads a lone Array; a lambda has no such reading and takes exactly one value.
      #
      # @param parameters_node — a `Prism::BlockParametersNode`, or nil for a block that declares none.
      # @param strict — whether the block is a lambda called directly ({SlotLanding}'s `strict`).
      def of_block(parameters_node, strict:)
        params = parameters_node&.parameters
        return NO_PARAMETERS if params.nil?

        rest = params.rest
        rest_declared = rest.is_a?(Prism::ImplicitRestNode) ? !strict : !rest.nil?
        [params.requireds.size, params.optionals.size, rest_declared, params.posts.size, keywords_of(params)]
      end

      # The demand of a numbered-parameter block. `maximum` is the highest `_N` the body reads
      # (`Prism::NumberedParametersNode#maximum`), not how many it reads: `proc { _2 }` takes two values.
      def of_numbered(maximum)
        [maximum, 0, false, 0, :none]
      end

      # The demand of an `it` block: one slot, which never spreads.
      def of_it = IT

      # The demand of an RBS function or block type.
      #
      # @param function — an `RBS::Types::Function`.
      # @return nil for an `RBS::Types::UntypedFunction` (`(?)`), which declares no parameter list.
      def of_rbs(function)
        return nil unless function.respond_to?(:required_positionals)

        keywords = function.required_keywords.empty? && function.optional_keywords.empty? &&
                   function.rest_keywords.nil?
        [function.required_positionals.size, function.optional_positionals.size,
         !function.rest_positionals.nil?, function.trailing_positionals.size, keywords ? :none : :declared]
      end

      def keywords_of(params)
        keyword_rest = params.keyword_rest
        return :forbidden if keyword_rest.is_a?(Prism::NoKeywordsParameterNode)

        params.keywords.empty? && keyword_rest.nil? ? :none : :declared
      end

      private_class_method :keywords_of
    end
  end
end
