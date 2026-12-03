# frozen_string_literal: true

module Rigor
  module Inference
    # Issue #3265 — a block's declared positional parameters by kind, each translated: the `required`, `optional`
    # and `trailing` lists, the `rest` element type (nil when the block declares no rest), and whether it declares a
    # keyword (`keywords`). {MethodDispatcher::RbsDispatch.block_param_types} answers `required + optional` alone,
    # which a block literal binds by position; a `for` index binds the values the block receives as one array,
    # keywords included as a Hash. ADR-116 WD14 (#3487, slice M3) moved it out of the RBS tier: it is the yield shape
    # every block-parameter source hands a binder.
    BlockSignature = Data.define(:required, :optional, :rest, :trailing, :keywords) do
      # Whether the block always receives exactly the required positionals.
      def fixed_arity? = optional.empty? && rest.nil? && trailing.empty?
    end
  end
end
