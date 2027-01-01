# frozen_string_literal: true

require_relative "../../type"
require_relative "../content_join"
require_relative "../../effects/object_effects"

module Rigor
  module Inference
    module RemoverNarrowing
      # Issue #4185 — a store after a remover took the `nil` out. The declared element type it narrowed allowed `nil`,
      # so a stored value that may be `nil` puts it back. A `Hash` mutator whose stores no argument type here spells
      # (`merge!`, `transform_values!`) leaves the value gradual; an `Array` one already does ({MutationRejoin}).
      module StoredNil
        VALUE_WRITES = %w[adds rewrites replaces].freeze
        private_constant :VALUE_WRITES

        module_function

        # `type` after the mutator `method_name` stored what `arg_types` say.
        def restore(type, method_name, arg_types)
          members = RemoverNarrowing.members_of(type).map do |member|
            next member unless member.is_a?(Type::Nominal) && member.type_args.any?

            arms = arms(member.class_name, method_name, arg_types)
            args = member.type_args.zip(arms).map { |arg, arm| arm ? Type::Combinator.union(arg, arm) : arg }
            args == member.type_args ? member : Type::Combinator.nominal_of(member.class_name, type_args: args)
          end
          Type::Combinator.union(*members)
        end

        # What each type parameter of a `class_name` gains.
        def arms(class_name, method_name, arg_types)
          case class_name
          when "Array" then [nil_among(ContentJoin.array_added_elements(method_name, arg_types))]
          when "Set" then [(nil_among(arg_types) if SetMutation::CONTENT_ADDERS.include?(method_name))]
          when "Hash"
            return [nil, unread_value(method_name)] unless ContentJoin::HASH_CONTENT_ADDERS.include?(method_name)

            [nil_among(arg_types.first(1)), nil_among(arg_types.last(1))]
          else []
          end
        end

        def nil_among(types)
          Type::Combinator.constant_of(nil) if types.any? { |type| Narrowing.narrow_non_nil(type) != type }
        end

        def unread_value(method_name)
          row = Effects::ObjectEffects.row("Hash", method_name)
          return nil if row.nil? || !row.values("receiver").intersect?(VALUE_WRITES)

          parts = row.values("parts")
          DynamicOrigin.untyped(ContentJoin::FLOOR) if parts.empty? || parts.include?("values")
        end
      end
    end
  end
end
