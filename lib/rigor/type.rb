# frozen_string_literal: true

module Rigor
  # Documentation-only ducktype module that names the contract every Rigor
  # type instance MUST satisfy. Concrete type classes do NOT include
  # Rigor::Type; the ducktype is observed structurally.
  #
  # See docs/internal-spec/internal-type-api.md for the binding contract.
  module Type
  end
end

require_relative "type/top"
require_relative "type/bot"
require_relative "type/dynamic"
require_relative "type/nominal"
require_relative "type/opened_nominal"
require_relative "type/singleton"
require_relative "type/constant"
require_relative "type/integer_range"
require_relative "type/float_range"
require_relative "type/tuple"
require_relative "type/hash_shape"
require_relative "type/data_class"
require_relative "type/data_instance"
require_relative "type/struct_class"
require_relative "type/struct_instance"
require_relative "type/union"
require_relative "type/difference"
require_relative "type/refined"
require_relative "type/intersection"
require_relative "type/interface"
require_relative "type/app"
require_relative "type/result"
require_relative "type/maybe"
require_relative "type/bound_method"
require_relative "type/accepts_result"
require_relative "type/combinator"
