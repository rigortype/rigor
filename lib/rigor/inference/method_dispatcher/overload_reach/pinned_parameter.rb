# frozen_string_literal: true

require "rbs"
require_relative "../../../type"
require_relative "../param_overlap"
require_relative "../rbs_dispatch/receiver_projection"

module Rigor
  module Inference
    module MethodDispatcher
      module OverloadReach
        # ADR-140 (#3790) — which parameters admit only specific values (a literal, `nil`, `bool`) or one shape (a
        # tuple, a record). A parameter is pinned when every alternative it spells, through `|`, `?` and aliases, is.
        module PinnedParameter
          ALIAS_DEPTH_LIMIT = ParamOverlap::ALIAS_DEPTH_LIMIT

          module_function

          def pinned?(rbs_type, loader)
            alternatives(rbs_type, loader).all? { |type| value?(type) || shape?(type) }
          end

          # Whether a parameter that takes part of `read` does so only through the values it pins: every alternative
          # that is no value is proven to take none of it.
          def value_dependent?(rbs_type, read, context, type_params)
            alternatives(rbs_type, context.loader).all? do |type|
              value?(type) || ParamOverlap.verdict(type, read, context, type_params) == :none
            end
          end

          # Whether `rbs_type` spells a tuple where `read` is an Array of unknown arity, or a record where it is a Hash
          # of unknown keys.
          def unread_shape?(rbs_type, read, loader)
            return false if read.is_a?(Type::Tuple) || read.is_a?(Type::HashShape)

            name, = RbsDispatch::ReceiverProjection.receiver_descriptor(read)
            return false if name.nil?

            alternatives(rbs_type, loader).any? do |type|
              shape?(type) && %i[equal subclass].include?(loader.class_ordering(name, shape_class(type)))
            end
          end

          # The `nil` of an optional is left out: it is a pinned value, so it decides none of the questions above.
          def alternatives(rbs_type, loader, depth = 0)
            case rbs_type
            when ::RBS::Types::Union then rbs_type.types.flat_map { |type| alternatives(type, loader, depth) }
            when ::RBS::Types::Optional then alternatives(rbs_type.type, loader, depth)
            when ::RBS::Types::Alias
              expanded = loader.expand_type_alias(rbs_type) if depth < ALIAS_DEPTH_LIMIT
              expanded ? alternatives(expanded, loader, depth + 1) : [rbs_type]
            else [rbs_type]
            end
          end

          def value?(type)
            type.is_a?(::RBS::Types::Literal) || type.is_a?(::RBS::Types::Bases::Nil) ||
              type.is_a?(::RBS::Types::Bases::Bool)
          end

          def shape?(type) = type.is_a?(::RBS::Types::Tuple) || type.is_a?(::RBS::Types::Record)

          # The class a shape's values have, as the descriptor of its carrier names it.
          def shape_class(type)
            carrier = type.is_a?(::RBS::Types::Tuple) ? Type::Combinator.tuple_of : Type::Combinator.hash_shape_of({})
            RbsDispatch::ReceiverProjection.receiver_descriptor(carrier).first
          end

          private_class_method :alternatives, :value?, :shape?, :shape_class
        end
      end
    end
  end
end
