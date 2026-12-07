# frozen_string_literal: true

require_relative "slot_rules"

module Rigor
  module Plugin
    class RbsInline < Base
      module ExtrbsComments
        # The gem reader's {SlotRules} hooks: how one `[key, payload]` lands in the gem's annotation list. Every
        # annotation added here is built by re-reading the `@rbs` comment that would state it, on the `@extrbs`
        # line's own line and column, so it is indistinguishable from one the gem built.
        module MemberSlots
          include SlotRules

          # The gem's method-type annotations, by name: this file loads before (and without) `rbs/inline`.
          METHOD_TYPE_ANNOTATIONS = %i[MethodTypeAssertion Method Dot3Assertion].freeze

          private

          # The `%a{rigor:v1:…}` annotation that says what the slot says, appended to the member. Returns it, or
          # `nil` when it cannot be spelled.
          def annotate(item)
            spelling = annotation_spelling(item)
            return nil if spelling.nil?

            annotation = ExtrbsComments.reparse(item.comment.location, ["# @rbs #{spelling}"])
            return nil unless annotation.is_a?(::RBS::Inline::AST::Annotations::RBSAnnotation)

            @parsing_result.annotations << annotation
            annotation
          end

          # Declares a slot nothing else states, as `@rbs key: type` would. Returns the annotation, or `nil`.
          def declare(item, type_text)
            annotation = ExtrbsComments.reparse(item.comment.location, ["# @rbs #{item.key}: #{type_text}"])
            return nil unless annotation.respond_to?(:type) && annotation.type

            @parsing_result.annotations << annotation
            annotation
          end

          def declared?(key)
            return true if method_typed?
            return true if key == :return && @member.assertion

            @parsing_result.each_annotation.any? { |annotation| declares?(annotation, key) && annotation.type }
          end

          def declares?(annotation, key)
            case annotation
            when ::RBS::Inline::AST::Annotations::ReturnType then key == :return
            when ::RBS::Inline::AST::Annotations::VarType then annotation.name == key
            else false
            end
          end

          def method_typed?
            @parsing_result.each_annotation.any? { |annotation| method_type_annotation?(annotation) }
          end

          def method_type_annotation?(annotation)
            METHOD_TYPE_ANNOTATIONS.any? { |name| annotation.is_a?(::RBS::Inline::AST::Annotations.const_get(name)) }
          end
        end
      end
    end
  end
end
