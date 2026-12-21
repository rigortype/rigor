# frozen_string_literal: true

require "prism"

module Rigor
  module Source
    # The block parameter a parameter list declares, read the same way at every site.
    #
    # `ParametersNode#block` holds a `BlockParameterNode` for `&block` and the anonymous `&`, and, from Prism 2.0
    # (Ruby 4.1 syntax), a `NoBlockParameterNode` for `&nil`, which declares that the method takes no block and has
    # no `name`. A reader that wants the method's block parameter treats `&nil` as no block parameter at all, the
    # answer it gives a list without one.
    module BlockParameter
      module_function

      # The `BlockParameterNode` of `parameters` (a `Prism::ParametersNode`, or anything else for a def or block
      # without one), or nil when it declares none or declares `&nil`.
      def of(parameters)
        return nil unless parameters.is_a?(Prism::ParametersNode)

        block = parameters.block
        block if block.is_a?(Prism::BlockParameterNode)
      end

      # The name of the block parameter {.of} answers: nil for the anonymous `&`, `&nil`, or none.
      def name_of(parameters)
        of(parameters)&.name
      end
    end
  end
end
