# frozen_string_literal: true

require "rbs"

module Rigor
  module SigGen
    # ADR-141 (#2542) — the `use` directives heading one file's inline RBS (`# @rbs use Ledger::Entry`). sig-gen copies
    # an inline declaration into `sig/`, where the file's imports do not reach, so each name an import resolves is
    # written as the absolute name RBS resolves it to (`Entry` -> `::Ledger::Entry`), in the member's types and in the
    # class names of its `rigor:v1:` payloads alike. Every other name is written as the file wrote it.
    #
    # A single clause (`use Ledger::Entry`, `use Ledger::Entry as E`) is resolved exactly. A wildcard (`use
    # Ledger::*`) imports what the built environment declares under its namespace. A run over the whole project sees
    # every such declaration; a run over some of its files does not (another file's inline declarations are not
    # synthesized), so there a relative name no clause resolves may still be one the wildcard imports, and the
    # member is reported unresolved ({#resolve} answers nil) rather than copied with a name that would mean another
    # class in `sig/`. A payload that quotes a literal, which this does not tokenize, is reported unresolved too.
    class InlineImports
      # A class name a `rigor:v1:` payload spells: not inside a word, not after `::` or `:` (a symbol), not after a
      # sigil.
      PAYLOAD_NAME = /(?<![\w:@$])(?:::)?[A-Z]\w*(?:::[A-Z]\w*)*/
      PAYLOAD_PREFIX = "rigor:v1:"
      private_constant :PAYLOAD_NAME, :PAYLOAD_PREFIX

      # @param directives — the file's parsed RBS directives.
      # @param table — a callable answering the `UseMap::Table` of the built environment when that environment holds
      #   every declaration of the project, else nil; called only for a wildcard.
      def initialize(directives, table)
        clauses = directives.grep(::RBS::AST::Directives::Use).flat_map(&:clauses)
        wildcard = clauses.any?(::RBS::AST::Directives::Use::WildcardClause)
        known = table.call if wildcard
        @unsure = wildcard && known.nil?
        @map = clauses.empty? ? nil : build(clauses, known || ::RBS::Environment::UseMap::Table.new.compute_children)
      end

      # The block's answer, or nil when it meets a name this cannot resolve.
      def resolve(&)
        catch(:unresolved, &)
      end

      def method_type(method_type)
        return method_type if @map.nil?

        method_type.map_type_bound { |bound| type(bound) }.map_type { |inner| type(inner) }
      end

      def type(type)
        return type if @map.nil?

        type.map_type_name { |name, _location, _type| name(name) }
      end

      # A `rigor:v1:` payload with each class name it spells resolved; any other annotation as written.
      def annotation(string)
        return string if @map.nil? || !string.start_with?(PAYLOAD_PREFIX)

        body = string.delete_prefix(PAYLOAD_PREFIX)
        throw :unresolved if body.match?(/["'`]/) && body.match?(PAYLOAD_NAME)

        PAYLOAD_PREFIX + body.gsub(PAYLOAD_NAME) { |spelling| name(::RBS::TypeName.parse(spelling)).to_s }
      end

      private

      def name(type_name)
        resolved = @map.resolve?(type_name)
        return resolved if resolved

        throw :unresolved if @unsure && !type_name.absolute?

        type_name
      end

      def build(clauses, table)
        map = ::RBS::Environment::UseMap.new(table: table)
        clauses.each do |clause|
          map.build_map(clause)
        rescue ::KeyError
          next
        end
        map
      end
    end
  end
end
