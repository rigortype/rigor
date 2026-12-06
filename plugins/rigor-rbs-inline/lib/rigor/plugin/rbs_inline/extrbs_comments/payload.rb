# frozen_string_literal: true

module Rigor
  module Plugin
    class RbsInline < Base
      module ExtrbsComments
        # What an `@extrbs` type position holds, decided once per payload:
        #
        # - `:plain` — plain RBS whose every alias and interface name resolves where the member is declared
        #   ({NameScope}; class names are RBS's to resolve), and not a Rigor refinement spelled like one. `@extrbs order: :asc | :desc` is valid (WD1) and is declared exactly
        #   as `@rbs order: :asc | :desc` would declare it, so RBS resolves its names.
        # - `:refined` — the `rigor:v1:` payload grammar reads it (`non-empty-string`, `Integer[1..10]`,
        #   `int_mask[1, 2]`). It attaches as the `%a{rigor:v1:…}` annotation; its erasure is the RBS type, when
        #   every name in the erasure, class names included, resolves.
        # - `:unknown` — anything else: an alias or interface nothing here resolves (`positive_int`, a project
        #   alias in `sig/`), or a payload neither grammar reads. `rbs` keeps the RBS reading, when there is one. It attaches as the annotation only, and
        #   the engine resolves it through plugin resolvers and the project's names or reports
        #   `dynamic.rbs-extended.unresolved`, the family a malformed `%a{rigor:v1:…}` already lands in. It never
        #   becomes an RBS type, because a type name RBS cannot resolve fails the whole class's definition build.
        #
        # Name resolution follows ADR-112 WD3's order: a refinement name first. A payload both grammars read is
        # plain only when the refinement reading erases to the same RBS type, so `int_mask[1, 2]` (an RBS alias
        # by shape) is a refinement and `Array[String]` is plain.
        module Payload
          Classified = Data.define(:kind, :refined, :erasure, :rbs)

          module_function

          def classify(payload, names)
            refined = refinement(payload)
            plain = rbs_type(payload, variables: names.variables)
            if plain && names.resolves?(plain) && (refined.nil? || erasure_of(refined).to_s == plain.to_s)
              return Classified.new(kind: :plain, refined: nil, erasure: plain, rbs: plain)
            end
            return Classified.new(kind: :unknown, refined: nil, erasure: nil, rbs: plain) if refined.nil?

            erasure = erasure_of(refined)
            erasure = nil unless erasure && names.resolves?(erasure, classes: true)
            Classified.new(kind: :refined, refined: refined, erasure: erasure, rbs: plain)
          end

          def erasure_of(refined)
            rbs_type(refined.erase_to_rbs.to_s)
          end

          def refinement(payload)
            return nil unless defined?(::Rigor::Builtins::ImportedRefinements)

            ::Rigor::Builtins::ImportedRefinements.parse(payload)
          rescue ::StandardError
            nil
          end

          def rbs_type(text, variables: [])
            ::RBS::Parser.parse_type(text, require_eof: true, variables: variables)
          rescue ::StandardError
            nil
          end

          # `text` with its lines joined and an rbs-inline `-- comment` suffix removed. A ` -- ` inside a string
          # literal is part of the type.
          def normalize(text)
            joined = text.to_s.gsub(/\s+/, " ")
            quote = nil
            joined.each_char.with_index do |char, index|
              if quote
                quote = nil if char == quote
              elsif ['"', "'"].include?(char)
                quote = char
              elsif index.positive? && joined[index - 1] == " " && joined[index, 3].match?(/\A--(?: |\z)/)
                return joined[0...index].strip
              end
            end
            joined.strip
          end
        end
      end
    end
  end
end
