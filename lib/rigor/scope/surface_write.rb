# frozen_string_literal: true

module Rigor
  class Scope
    # ADR-137 WD1 (#3774 slice S1) — one surface write: a site that changes what some `C#n` dispatches to, filed at
    # the primitive verb that performs it. A row is plain frozen data, so the seed bundle round-trips it and a pool
    # worker can share it:
    #
    #   [start_offset, line, verb, side, kind, target, payload]
    #
    # - `verb` — the verb as a String (`"define_method"`, `"private"`, `"include"`, `"def"`, `"alias"`, …). Not a
    #   Symbol: the discovery shape gate reads a `:private` leaf as a visibility value.
    # - `side` — `:instance` or `:singleton`.
    # - `kind` — where the write lands on the target's chain: `:table`, `:prepend`, `:include`, `:object_singleton`.
    # - `target` — symbolic, resolved by the reader (WD7), so an edit elsewhere never rewrites a row:
    #   `[:const, [candidates]]` (a constant as written, its qualified readings innermost first), `[:sub, T]`,
    #   `[:inst, T]`, `[:fresh, T_or_nil]`, `[:mixers, T, hook_name]`, `[:top]`.
    # - `payload` — `[:names, [Symbol…]]`, `[:closure, [[candidates]…]]` (one list per module argument), or `[:every]`.
    #
    # No reader in the engine reads a row yet (S2 adds the first); `rigor doctor` lists the unbounded ones (WD6).
    # The functions here are the only place a row is indexed.
    module SurfaceWrite
      SIDES = %i[instance singleton].freeze
      KINDS = %i[table prepend include object_singleton].freeze
      TOP = [:top].freeze
      EVERY = [:every].freeze

      # The one row a classifier failure files for a whole file: fail-closed, and listed by `rigor doctor`.
      UNCLASSIFIED = [0, 0, "unclassified", :instance, :table, TOP, EVERY].freeze
      # The verbs whose `Every` payload is code, not a name: a string evaluation or a passed block (a class factory's
      # `new` / `define` among them).
      EVALUATOR_VERBS = %w[class_eval module_eval instance_eval class_exec module_exec instance_exec new define].freeze
      STRING_EVALUATOR_VERBS = %w[class_eval module_eval instance_eval].freeze

      module_function

      def build(node, verb:, side:, kind:, target:, payload:)
        location = node.location
        Ractor.make_shareable([location.start_offset, location.start_line, verb.to_s, side, kind, target, payload])
      end

      def start_offset(row) = row[0]
      def line(row) = row[1]
      def verb(row) = row[2]
      def side(row) = row[3]
      def kind(row) = row[4]
      def target(row) = row[5]
      def payload(row) = row[6]

      def top?(row) = target(row) == TOP
      def every?(row) = payload(row) == EVERY

      # `Top × Every`: a row no bound reaches and whose names are not known (WD6).
      def unbounded?(row) = top?(row) && every?(row)

      def unclassified?(row) = verb(row) == "unclassified"

      # A sentence for `rigor doctor`: `"define_method on a receiver no bound reaches, with a computed name or
      # module"`; an evaluator's row with code no literal fixes reads as an evaluation.
      def describe(row)
        return "a file the surface-write classifier could not read" if unclassified?(row)
        return describe_evaluation(row) if every?(row) && EVALUATOR_VERBS.include?(verb(row))

        "#{verb(row)} on #{describe_target(target(row))}, #{describe_payload(payload(row))}"
      end

      def describe_target(target)
        case target
        in [:const, [name, *]] then name
        in [:sub, inner] then "#{describe_target(inner)} or a subclass"
        in [:inst, inner] then "an instance of #{describe_target(inner)}"
        in [:fresh, *] then "a class made at the site"
        in [:mixers, inner, hook] then "what mixes in #{describe_target(inner)} (#{hook})"
        else "a receiver no bound reaches"
        end
      end

      # `"string evaluation on a receiver no bound reaches (class_eval, or a block passed to it)"`.
      def describe_evaluation(row)
        written = verb(row)
        what = STRING_EVALUATOR_VERBS.include?(written) ? "string evaluation" : "evaluation of a passed block"
        how = STRING_EVALUATOR_VERBS.include?(written) ? "#{written}, or a block passed to it" : written
        "#{what} on #{describe_target(target(row))} (#{how})"
      end

      def describe_payload(payload)
        case payload
        in [:names, names] then "naming #{names.join(', ')}"
        in [:closure, lists] then "mixing in #{lists.map(&:first).join(', ')}"
        else "with a computed name or module"
        end
      end

      private_class_method :describe_target, :describe_payload, :describe_evaluation
    end
  end
end
