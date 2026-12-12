# frozen_string_literal: true

require_relative "../../../type"
require_relative "../../block_signature"
require_relative "../../dynamic_origin"
require_relative "../keyword_arguments"
require_relative "../param_overlap"

module Rigor
  module Inference
    module MethodDispatcher
      module OverloadReach
        # ADR-140 WD2 and WD3 (#3790) — what one call reaches, and the two answers made from it. Frozen, so the return
        # path and the block probe read the same value.
        #
        # - `arms`: the {ReachedArm}s, in declared order; empty when no arm takes the call ({#none?}).
        # - `sole`: the method's only overload, or nil when it declares several. One overload is not selected, so the
        #   return is its return whatever was reached.
        # - `args`: the argument types as given.
        # - `complete`: whether every argument list is proven to reach an arm ({Coverage}).
        # - `gradual`: whether a `Dynamic`'s facet was read member by member.
        #
        # Neither answer translates RBS. Each yields `(method_type, args)`, the arguments being the list that reached
        # the overload, and combines what the block returns.
        Reached = Data.define(:arms, :sole, :args, :complete, :gradual) do
          class << self
            # `walks` holds the `[list, steps]` pair of each argument list.
            def of(arms, walks, sole, args, complete)
              steps = walks.flat_map { |list, walk| walk.map { |step| [step, list] } }
              reached = arms.filter_map do |arm|
                taken = steps.select { |step, _| step.arm.equal?(arm) }
                reached_arm(arm, taken) unless taken.empty?
              end
              new(reached.freeze, sole, args, complete, walks.any? { |list, _| list.any?(&:gradual) })
            end

            private

            def reached_arm(arm, taken)
              verdict = taken.map { |step, _| step.verdict }.min_by { |found| ParamOverlap::VERDICTS.index(found) }
              ReachedArm.new(arm.overloads, verdict, taken.map { |_, list| list.map(&:given).freeze }.uniq.freeze)
            end
          end

          def none? = arms.empty?

          # WD3's return column: a {ReturnAnswer}, or nil where the call declines to the later tiers, because no arm
          # takes it or because the block answered nil for a return it could not translate.
          def return_answer(&)
            return sole_answer(&) if sole

            returns = arms.flat_map do |arm|
              arm.argument_lists.map { |list| TieReturn.of(arm.overloads, list, &) }
            end
            return nil if returns.empty? || returns.any?(&:nil?)

            types = returns.map(&:type).uniq
            joined = Type::Combinator.union(*types)
            if join_gradual?(returns, types)
              joined = DynamicOrigin.dynamic(joined, DynamicOrigin::INFERRED_RETURN_UNTYPED)
            end
            ReturnAnswer.new(joined, returns.any?(&:optimistic))
          end

          # WD3's block column: the parameters every reached overload declares alike, or nil. An argument list no arm
          # takes leaves nothing to agree with. One arm's lists are joined, argument by argument, before the arms are
          # compared: `[T] (T) { (T) -> void }` declares one parameter whichever member of a union reaches it.
          def block_answer
            return nil unless complete

            answers = arms.flat_map do |arm|
              given = joined_arguments(arm.argument_lists)
              arm.overloads.map { |method_type| yield(method_type, given) }
            end
            answers.first if answers.all? { |answer| VaryingBlockSupply.agree?(answer, answers.first) }
          end

          private

          # Every list spells the same call, so they are of one length.
          def joined_arguments(lists)
            return lists.first if lists.size == 1

            lists.transpose.map { |members| Type::Combinator.union(*members.uniq) }
          end

          def sole_answer
            type = yield(sole, args)
            type && ReturnAnswer.new(type, false)
          end

          # One return, however many arms spell it, needs no join. A tie's own join, and a list no arm takes, stay
          # gradual whatever the count.
          def join_gradual?(returns, types)
            return true if !complete || returns.any?(&:gradual)

            types.size > 1 && arms.size > 1 && (gradual || arms.any? { |arm| arm.verdict == :unknown })
          end
        end

        # One reached arm: its tied `overloads` (one when it is no tie), its weakest `verdict` over the argument lists
        # that reach it, and those `argument_lists`.
        ReachedArm = Data.define(:overloads, :verdict, :argument_lists)

        # The return WD3 answers. `optimistic` asks the caller for the `OptimisticOrigin` mark: a tie's `nil` was left
        # out of `type`.
        ReturnAnswer = Data.define(:type, :optimistic)

        # What one arm returns. A tie whose returns differ only by `nil` answers the other return, marked
        # `optimistic`; any other tie answers their union, marked `gradual`.
        TieReturn = Data.define(:type, :optimistic, :gradual) do
          class << self
            def of(overloads, args)
              types = overloads.map { |method_type| yield(method_type, args) }
              return nil if types.any?(&:nil?)

              types = types.uniq
              return new(types.first, false, false) if types.size == 1

              present = types.filter_map { |type| without_nil(type) }.uniq
              return new(present.first, true, false) if present.size == 1 && !present.first.is_a?(Type::Bot)

              new(Type::Combinator.union(*types), false, true)
            end

            private

            # `type` without its `nil`, or nil when it holds nothing else.
            def without_nil(type)
              members = type.is_a?(Type::Union) ? type.members : [type]
              kept = members.reject { |member| KeywordArguments.nil_member?(member) }
              return type if kept.size == members.size

              Type::Combinator.union(*kept) unless kept.empty?
            end
          end
        end
      end
    end
  end
end
