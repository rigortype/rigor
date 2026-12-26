# frozen_string_literal: true

require_relative "../../type"

module Rigor
  module Inference
    module Narrowing
      # Issue #3445 — the falsey edges of the `when` literal conditions that can exhaust a `case` subject, so the
      # absent `else` of an exhaustive `case`/`when` drops its `nil` arm ({Narrowing.exhausted_when_case?}). The
      # truthy edges and the condition dispatch stay in `Narrowing.case_when_types`.
      module CaseLiterals
        module_function

        # The falsey edge of `(low..high) === n` on an Integer-rooted `type`: each member keeps the part outside
        # `[low, high]`, which is what a failed `Range#===` on an Integer proves. A member the range covers collapses
        # to `Bot`, one it overlaps at an end is trimmed (`Integer[1..6]` minus `1..3` is `Integer[4..6]`), and one
        # it splits keeps both pieces (`Integer[1..6]` minus `3..4` is `Integer[1..2] | Integer[5..6]`). An open end
        # is a symbolic infinity and leaves no piece on its side.
        def integer_outside_range(type, low, high)
          if type.is_a?(Type::Union)
            return Type::Combinator.union(*type.members.map { |m| integer_outside_range(m, low, high) })
          end

          below = low.is_a?(Integer) ? Narrowing.narrow_integer_comparison(type, :<, low) : Type::Combinator.bot
          above = high.is_a?(Integer) ? Narrowing.narrow_integer_comparison(type, :>, high) : Type::Combinator.bot
          Type::Combinator.union(below, above)
        end

        # Issue #4207 — `falsey_acc` past a failed Integer literal or range (`tested`, an Integer or a `[low, high]`) on
        # a subject that mixes Integers with an untyped part (`Integer | untyped`, an `Array[Integer]` element after
        # an untyped `<<`): its Integer members keep what the test left and the untyped part stays, so clauses that
        # cover every Integer leave the untyped part alone. nil for any other subject. The block tells whether a
        # member is Integer-rooted.
        def integers_beside_untyped(current, falsey_acc, tested, &)
          return nil if tested.nil? || !current.is_a?(Type::Union)

          untyped, listed = current.members.partition { |member| member.is_a?(Type::Dynamic) }
          return nil if untyped.empty? || !listed.all?(&)

          members = falsey_acc.is_a?(Type::Union) ? falsey_acc.members : [falsey_acc]
          Type::Combinator.union(*members.map { |member| untested_part(member, tested) })
        end

        def untested_part(member, tested)
          return member if member.is_a?(Type::Dynamic)
          return integer_outside_range(member, *tested) if tested.is_a?(Array)

          Narrowing.narrow_integer_not_equal(member, tested)
        end

        # Issue #4375 — `body`, the match edge of a `when` clause or a `===`, with the number-Range mark on the subject
        # local of `slot` ({Scope#with_range_narrowing_mark}) when one of `conditions` is a Range with a number endpoint
        # and the value it tested was one Rigor knew nothing about: untyped, `top`, or a union with such a part. A known
        # type narrows as `is_a?(Numeric)` narrows it and is not marked.
        def mark_range_numeric(body, slot, conditions)
          return body unless slot.kind == :local
          return body unless unknown_part?(slot.current) && conditions.any? { |condition| number_range?(condition) }

          body.with_range_narrowing_mark(slot.name)
        end

        # Issue #4375 — a later predicate or `when` clause binds a local through `with_local`, which drops the
        # number-Range mark. An edge that leaves a marked local with no type it did not hold in `scope` keeps
        # it (`n.times if n`, the `else` of an inner `case`); one that reads it as anything else does not.
        def keep_range_marks(scope, edges)
          names = scope.range_narrowing_names
          return edges if names.empty?

          edges.map do |edge|
            names.reduce(edge) do |acc, name|
              within?(acc.local(name), scope.local(name)) ? acc.with_range_narrowing_mark(name) : acc
            end
          end
        end

        def within?(narrowed, held)
          held_members = held.is_a?(Type::Union) ? held.members : [held]
          members = narrowed.is_a?(Type::Union) ? narrowed.members : [narrowed]
          members.all? { |member| held_members.include?(member) }
        end

        def number_range?(node)
          node = node.body.body.first while node.is_a?(Prism::ParenthesesNode) && node.body.is_a?(Prism::StatementsNode)
          return false unless node.is_a?(Prism::RangeNode)

          [node.left, node.right].any? { |end_| end_.is_a?(Prism::IntegerNode) || end_.is_a?(Prism::FloatNode) }
        end

        def unknown_part?(type)
          members = type.is_a?(Type::Union) ? type.members : [type]
          members.any? { |member| member.is_a?(Type::Dynamic) || member.is_a?(Type::Top) }
        end

        # A class-guard result for a `when` condition. A Range that missed the Integer rule reads as a guard on its
        # endpoints' class (`Numeric`, `String`), which holds on its truthy edge, but a failed `(a..b) === v` proves
        # only that `v` is outside `[a, b]`, not that it is no `String`: its falsey edge keeps `falsey_acc` and the
        # `case` its unmatched path (`case s when "a".."m" then 1 end` on `s: String` is `1 | nil`). `condition` is
        # unwrapped of its parentheses.
        def class_fallback(condition, result, falsey_acc)
          return result unless condition.is_a?(Prism::RangeNode)

          result.merge(falsey: falsey_acc, fully_narrowable: false)
        end

        # `:a === x` is `Symbol#==`, so on a subject that is a finite union of trusted literals (`:a | :b`) a plain
        # Symbol literal condition keeps the members equal to `:a` on the truthy edge and removes them on the falsey
        # edge. nil for any other condition, and for a broader subject (`Symbol`, `Dynamic`), which has no known
        # domain to remove a literal from. `condition` is unwrapped of its parentheses.
        def symbol_when_result(current, condition, falsey_acc)
          return nil unless condition.is_a?(Prism::SymbolNode) && condition.value_loc
          return nil unless Complements.finite_trusted_literal_domain?(current)

          symbol = Type::Combinator.constant_of(condition.unescaped.to_sym)
          {
            truthy: Complements.narrow_finite_equal(current, symbol),
            falsey: Complements.narrow_finite_not_equal(falsey_acc, symbol),
            fully_narrowable: true
          }
        end
      end
    end
  end
end
