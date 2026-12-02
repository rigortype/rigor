# frozen_string_literal: true

require "prism"

module Rigor
  module LanguageServer
    class LocalRename
      # ADR-136 WD9 gate 4, run on every rename before it is offered: the edited buffer's tree equals the original's
      # with the new name at the binding's occurrences and in its scope's `locals`, and nothing else changed. Node
      # classes, every non-location field and every `depth` are compared; locations are not, since the edit moves
      # them. A shorthand `x:` the edit expanded to `x: new` compares as its value.
      class Isomorphism
        # @param binding — the {Reflection::LocalBinding} being renamed, read from the original tree.
        # @param new_name — the new name, a Symbol.
        def initialize(binding, new_name)
          @new_name = new_name
          @old_name = binding.name
          @scope_node = binding.scope_node
          @occurrence_nodes = {}.compare_by_identity
          binding.occurrences.each { |occ| @occurrence_nodes[occ.node] = true }
        end

        def same?(original, edited)
          original = original.value if expanded_shorthand?(original, edited)
          return false unless original.instance_of?(edited.class)

          Prism::Reflection.fields_for(original.class).all? do |field|
            # `flags` is protected on every node.
            same_field?(field, original, original.send(field.name), edited.send(field.name))
          end
        end

        private

        def expanded_shorthand?(original, edited)
          original.is_a?(Prism::ImplicitNode) && !edited.is_a?(Prism::ImplicitNode) &&
            @occurrence_nodes.key?(original.value)
        end

        def same_field?(field, node, before, after)
          case field
          when Prism::Reflection::LocationField, Prism::Reflection::OptionalLocationField then true
          when Prism::Reflection::NodeField, Prism::Reflection::OptionalNodeField then same_child?(before, after)
          when Prism::Reflection::NodeListField
            before.size == after.size && before.zip(after).all? { |pair| same?(*pair) }
          when Prism::Reflection::ConstantField, Prism::Reflection::OptionalConstantField
            after == (field.name == :name && @occurrence_nodes.key?(node) ? @new_name : before)
          when Prism::Reflection::ConstantListField then after == expected_names(field, node, before)
          else before == after
          end
        end

        def same_child?(before, after)
          return after.nil? if before.nil?

          !after.nil? && same?(before, after)
        end

        def expected_names(field, node, names)
          return names unless field.name == :locals && node.equal?(@scope_node)

          names.map { |name| name == @old_name ? @new_name : name }
        end
      end
    end
  end
end
