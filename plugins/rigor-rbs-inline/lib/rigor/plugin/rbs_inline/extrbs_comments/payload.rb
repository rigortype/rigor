# frozen_string_literal: true

module Rigor
  module Plugin
    class RbsInline < Base
      module ExtrbsComments
        # What an `@extrbs` type position holds, decided once per payload:
        #
        # - `:plain` — plain RBS, and not a Rigor refinement spelled like one. `@extrbs order: :asc | :desc` is
        #   valid (WD1) and is declared exactly as `@rbs order: :asc | :desc` would declare it.
        # - `:refined` — the `rigor:v1:` payload grammar reads it (`non-empty-string`, `Integer[1..10]`,
        #   `int_mask[1, 2]`). It attaches as the `%a{rigor:v1:…}` annotation, and its erasure is the RBS type.
        # - `:unknown` — neither reads it here. A plugin resolver or the project's names may still, so it attaches
        #   as the annotation, and the engine resolves it or reports `dynamic.rbs-extended.unresolved` there, the
        #   family a malformed `%a{rigor:v1:…}` already lands in. It never becomes an RBS type.
        #
        # Name resolution follows ADR-112 WD3's order: a refinement name first. A payload both grammars read is
        # plain only when the refinement reading erases to the same RBS type, so `int_mask[1, 2]` (an RBS alias
        # by shape) is a refinement and `Array[String]` is plain.
        module Payload
          Classified = Data.define(:kind, :refined, :erasure)

          module_function

          def classify(payload)
            refined = refinement(payload)
            plain = rbs_type(payload)
            erasure = refined && rbs_type(refined.erase_to_rbs.to_s)
            if plain && (refined.nil? || erasure.to_s == plain.to_s)
              Classified.new(kind: :plain, refined: nil, erasure: plain)
            elsif refined
              Classified.new(kind: :refined, refined: refined, erasure: erasure)
            else
              Classified.new(kind: :unknown, refined: nil, erasure: nil)
            end
          end

          def refinement(payload)
            return nil unless defined?(::Rigor::Builtins::ImportedRefinements)

            ::Rigor::Builtins::ImportedRefinements.parse(payload)
          rescue ::StandardError
            nil
          end

          def rbs_type(text)
            ::RBS::Parser.parse_type(text, require_eof: true)
          rescue ::StandardError
            nil
          end

          # `payload` with its lines joined and an rbs-inline `-- comment` suffix removed.
          def normalize(text)
            text.to_s.gsub(/\s+/, " ").sub(/\s--(?:\s.*)?\z/, "").strip
          end
        end
      end
    end
  end
end
