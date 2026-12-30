# frozen_string_literal: true

module Rigor
  module Inference
    module MethodDispatcher
      module ParamOverlap
        # A method type parameter's bounds, read where the rbs version has them. `TypeParam#lower_bound_type` exists
        # from rbs 4.0 and the gemspec admits 3.x, so a version without it reads as no lower bound; an upper bound
        # falls back to `upper_bound`, as `RbsDispatch::TypeVarBinding` reads it.
        module Bounds
          module_function

          def upper(type_param)
            type_param.respond_to?(:upper_bound_type) ? type_param.upper_bound_type : type_param.upper_bound
          end

          def lower(type_param)
            type_param.respond_to?(:lower_bound_type) ? type_param.lower_bound_type : nil
          end
        end
      end
    end
  end
end
