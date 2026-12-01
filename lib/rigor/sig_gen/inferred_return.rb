# frozen_string_literal: true

require_relative "../type"
require_relative "../inference/def_return_typer"

module Rigor
  module SigGen
    # The return type `rigor sig-gen` proposes for an unsigned `def`, and the bracket rule its RBS line spells it with.
    # Shared with the language server's return-type inlay hint (#2727), so the hint and the proposal agree on what the
    # body proves.
    module InferredReturn
      module_function

      # Mirrors the `def.return-type-mismatch` rule's body-type extraction: the implicit-return expression typed under
      # the scope the indexer associated with the body, unioned with every explicit `return` that exits the method
      # ({Rigor::Inference::DefReturnTyper}, with the lookup `nil` a signature must keep). Nil when the body cannot be
      # typed.
      def infer(def_node, scope_index)
        absorb_empty_literals(Inference::DefReturnTyper.call(def_node, scope_index, keep_lookup_nil: true))
      end

      # Issue #1153 — an empty-collection early return (`return [] if table.empty?`) types its arm `[]`, which the
      # engine's union keeps beside a sibling `Array[E]` arm on purpose (the empty tuple is a distinct shape). A
      # signature has no use for the distinction: `[]` is an `Array[E]` for every `E`, so `Array[E] | []` is just
      # `Array[E]`, and the leftover `[]` arm made the proposal read as if the empty literal pinned the element.
      # Issue #1149 — the same holds for the empty closed hash shape `{}` (a frozen empty fallback,
      # `table[key] || EMPTY`) beside a `Hash[K, V]` nominal. Each empty literal is absorbed only beside its OWN
      # nominal: a `[]` beside a `Hash` arm, or a `{}` beside an `Array` arm, is untouched. A lone empty literal,
      # one beside another tuple / shape (`[1, 2] | []`), an open `{ ... }` shape, and a non-empty shape are
      # untouched too, since each of those is information the declaration should keep.
      def absorb_empty_literals(type)
        return type unless type.is_a?(Type::Union)

        kept = type.members.reject { |member| absorbed_empty_literal?(member, type.members) }
        kept.size == type.members.size ? type : Type::Combinator.union(*kept)
      end

      def absorbed_empty_literal?(member, members)
        if member.is_a?(Type::Tuple) && member.elements.empty?
          nominal_arm?(members, "Array")
        elsif member.is_a?(Type::HashShape) && member.pairs.empty? && member.closed?
          nominal_arm?(members, "Hash")
        else
          false
        end
      end

      def nominal_arm?(members, class_name)
        members.any? { |member| member.is_a?(Type::Nominal) && member.class_name == class_name }
      end

      # RBS / Steep require return-position unions to be parenthesised when they appear bare at the top level of
      # a method type — `def m: () -> 0 | 1` fails the parser because the trailing `| 1` isn't a valid
      # method-type start. Wrap when the erased form is a top-level union; single types and already-bracketed
      # forms (e.g. `Array[A | B]`) parse without wrapping.
      def paren_wrap_union(rendered)
        top_level_union?(rendered) ? "(#{rendered})" : rendered
      end

      def top_level_union?(rendered)
        top_level_union_parts(rendered).size > 1
      end

      # The members of an erased type split at its top-level ` | `, brackets respected: `Array[A | B] | nil` is
      # `["Array[A | B]", "nil"]`.
      def top_level_union_parts(rendered)
        parts = []
        depth = 0
        start = 0
        rendered.each_char.with_index do |ch, i|
          case ch
          when "(", "[", "{" then depth += 1
          when ")", "]", "}" then depth -= 1
          when " "
            if depth.zero? && rendered[i + 1] == "|" && rendered[i + 2] == " "
              parts << rendered[start...i]
              start = i + 3
            end
          end
        end
        parts << rendered[start..]
      end
    end
  end
end
