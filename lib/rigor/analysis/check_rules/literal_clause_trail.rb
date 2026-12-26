# frozen_string_literal: true

require "prism"

require_relative "../../inference/narrowing"

module Rigor
  module Analysis
    module CheckRules
      # Issue #4255 — a literal `in` pattern narrows the subject, which types the code and reports nothing: a clause or
      # `else` of `case … in` that is dead only by that narrowing would be a new row on programs that were silent before
      # it. So once one has narrowed, {UnreachableClauseCollector} reports only what the class patterns alone leave
      # dead, which this follows clause by clause.
      class LiteralClauseTrail
        # @param entry_type — the subject's type entering the `case`.
        def initialize(scope_index, subject_name, entry_type)
          @scope_index = scope_index
          @subject_name = subject_name
          @by_class = entry_type
          @narrowed = false
        end

        # Takes the next clause: whether it may be judged, and the verdict kind the class patterns alone give it (nil to
        # read it off the flow).
        def step(clause)
          verdict = [judge?(clause), kind]
          record(clause)
          verdict
        end

        # Whether the `else` is dead only by a literal pattern's narrowing.
        def silences_else?
          @narrowed && !@by_class.is_a?(Type::Bot)
        end

        private

        # Nothing has narrowed by a literal yet, or the class patterns alone kill the clause.
        def judge?(clause)
          return true unless @narrowed
          return true if @by_class.is_a?(Type::Bot)

          name, scope = class_pattern_of(clause)
          return false if name.nil?

          Inference::Narrowing.narrow_class(@by_class, name, environment: scope.environment, scope: scope)
                              .is_a?(Type::Bot)
        end

        def kind
          return nil unless @narrowed

          @by_class.is_a?(Type::Bot) ? :prior_exhaustion : :disjoint
        end

        def record(clause)
          @narrowed ||= literal_narrows?(clause)
          name, scope = class_pattern_of(clause)
          return if name.nil?

          @by_class = Inference::Narrowing.narrow_not_class(@by_class, name,
                                                            environment: scope.environment, scope: scope)
        end

        # True when the literal pattern of `clause` removes a member from the subject it is entered with.
        def literal_narrows?(clause)
          entry = @scope_index[clause.pattern]
          subject_type = entry&.local(@subject_name)
          !subject_type.nil? && Inference::Narrowing::InPatterns.literal_removes?(clause.pattern, subject_type, entry)
        end

        # `[class name, scope]` for an `in C` / `in C => x` clause, or nil.
        def class_pattern_of(clause)
          node = Inference::Narrowing::InPatterns.bare_class_node(clause.pattern)
          scope = @scope_index[clause.pattern]
          name = node && scope && Inference::Narrowing.lexical_class_name(node, scope)
          name && [name, scope]
        end
      end
    end
  end
end
