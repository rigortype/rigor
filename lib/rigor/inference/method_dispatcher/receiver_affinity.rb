# frozen_string_literal: true

require_relative "../../type"

module Rigor
  module Inference
    module MethodDispatcher
      # Stable-sort an overload list so that "receiver-affinity" arms come first. An overload is
      # receiver-affinity-matching when every positional param's class equals `self_type`'s class name OR
      # is one of its proper RBS ancestors. The canonical case the helper exists for: when `bigdecimal`'s
      # stdlib RBS reopens `Integer#+` at the FRONT of the overload list with `(BigDecimal) -> BigDecimal`,
      # that disjoint-sibling arm would win every dispatch for `Integer#+(?)` by overload-list position
      # alone, returning a spurious `BigDecimal` for plain integer arithmetic. Demoting the arm honours the
      # coerce convention: when the arg type is unknown or itself an Integer, the receiver-preserving
      # `(Integer) -> Integer` arm should win.
      #
      # No-op when (a) the environment can't answer `class_ordering` (nil env), or (b) the receiver isn't a
      # nominal / singleton carrying a class name. The partition is stable, so within each bucket the
      # RBS-declared order is preserved.
      module ReceiverAffinity
        module_function

        def reorder(overloads, self_type:, environment:)
          return overloads if environment.nil? || overloads.size <= 1

          self_class_name = self_type_class_name(self_type)
          return overloads if self_class_name.nil?
          # A list with no affinity arm behind a non-affinity arm is already in order -- the common case,
          # answered without the partition's three arrays (#775).
          return overloads unless out_of_order?(overloads, self_class_name, environment)

          affinity, other = overloads.partition do |mt|
            overload_param_classes_in_ancestry?(mt, self_class_name, environment)
          end
          affinity + other
        end

        class << self
          private

          def self_type_class_name(self_type)
            case self_type
            when Type::Nominal, Type::Singleton then self_type.class_name
            end
          end

          # True when some affinity arm follows a non-affinity arm, i.e. the stable partition would move it.
          def out_of_order?(overloads, self_class_name, environment)
            other_seen = false
            overloads.each do |mt|
              if overload_param_classes_in_ancestry?(mt, self_class_name, environment)
                return true if other_seen
              else
                other_seen = true
              end
            end
            false
          end

          # `RBS::Types::UntypedFunction` (a `(?)` method type, e.g. core's `Proc#call`) declares no
          # parameters and exposes none of the per-arity accessors. It has no param classes to compare
          # against the receiver, so it carries no affinity either way.
          def overload_param_classes_in_ancestry?(method_type, self_class_name, environment)
            fun = method_type.type
            return false unless fun.respond_to?(:required_positionals)

            required = fun.required_positionals
            optional = fun.optional_positionals
            trailing = fun.trailing_positionals
            return false if required.empty? && optional.empty? && trailing.empty?

            # The three lists are checked in place rather than concatenated (#775).
            required.all? { |param| param_class_in_ancestry?(param.type, self_class_name, environment) } &&
              optional.all? { |param| param_class_in_ancestry?(param.type, self_class_name, environment) } &&
              trailing.all? { |param| param_class_in_ancestry?(param.type, self_class_name, environment) }
          end

          # Walks Optional and Union one level so `(Numeric?)` and `(Integer | Float)` still classify when
          # every branch sits in the ancestry. Non-`ClassInstance` shapes (Alias / Interface / Intersection
          # / type variables) don't carry a clean class identity and therefore disqualify the overload from
          # the affinity bucket.
          def param_class_in_ancestry?(rbs_type, self_class_name, environment)
            case rbs_type
            when RBS::Types::ClassInstance
              class_in_ancestry?(rbs_type.name.to_s.delete_prefix("::"), self_class_name, environment)
            when RBS::Types::Optional
              param_class_in_ancestry?(rbs_type.type, self_class_name, environment)
            when RBS::Types::Union
              rbs_type.types.all? { |t| param_class_in_ancestry?(t, self_class_name, environment) }
            else
              false
            end
          end

          def class_in_ancestry?(param_class_name, self_class_name, environment)
            return true if param_class_name == self_class_name

            %i[equal subclass].include?(environment.class_ordering(self_class_name, param_class_name))
          end
        end
      end
    end
  end
end
