# frozen_string_literal: true

require_relative "../../type"
require_relative "../untyped_arm"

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

        # The `when` result of the same test, `outside` being its falsey edge (nil where {.integers_beside_untyped} does
        # not apply). nil for a range over a subject that lists no value, which reads as a guard on `Integer`.
        def integer_beside_untyped_result(current, outside, tested)
          return nil if outside.nil?

          truthy = integers_matched(current, tested) || (current unless tested.is_a?(Array))
          truthy && { truthy: truthy, falsey: outside, fully_narrowable: true }
        end

        # Issue #4218 — its truthy edge where the subject lists values (`0 | 1 | untyped`): the listed Integers the test
        # admits, beside the untyped part. nil where the subject lists none (`Integer | untyped`).
        def integers_matched(current, tested)
          return nil unless (typed = UntypedArm.typed_part(current))
          return UntypedArm.beside(Narrowing.narrow_integer_equal(typed, tested)) unless tested.is_a?(Array)

          low, high = tested
          UntypedArm.beside(Narrowing.narrow_integer_comparison(Narrowing.narrow_integer_comparison(typed, :>=, low),
                                                                :<=, high))
        end

        def untested_part(member, tested)
          return member if member.is_a?(Type::Dynamic)
          return integer_outside_range(member, *tested) if tested.is_a?(Array)

          Narrowing.narrow_integer_not_equal(member, tested)
        end

        # Issue #4218 — `falsey_acc` past a failed test against `literal` on a subject that lists values beside an
        # untyped part (`:a | :b | untyped`): the listed value goes and the untyped part stays. nil for any other
        # subject.
        def listed_beside_untyped(current, falsey_acc, literal)
          return nil unless UntypedArm.typed_part(current)

          left = UntypedArm.typed_part(falsey_acc)
          return falsey_acc if left.nil?

          UntypedArm.beside(Complements.narrow_finite_not_equal(left, literal))
        end

        # The truthy edge of the same test: the literal, beside the untyped part.
        def listed_equal(current, literal)
          UntypedArm.beside(literal) if UntypedArm.typed_part(current)
        end

        # The literals a collection of a known shape surely holds: a tuple's elements, a hash shape's keys.
        def listed_values(collection)
          case collection
          when Type::Tuple then collection.elements.grep(Type::Constant)
          when Type::HashShape then collection.required_keys.map { |key| Type::Combinator.constant_of(key) }
          else []
          end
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

          symbol = Type::Combinator.constant_of(condition.unescaped.to_sym)
          unless Complements.finite_trusted_literal_domain?(current)
            falsey = listed_beside_untyped(current, falsey_acc, symbol)
            return falsey && { truthy: listed_equal(current, symbol), falsey: falsey, fully_narrowable: true }
          end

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
