# frozen_string_literal: true

require "rbs"

module Rigor
  class Environment
    module MemberConsistency
      # Issue #3827 — the `use` directives heading one RBS source (`use Ledger::Entry`, which an inline file's
      # `# @rbs use` writes). RBS resolves a relative type name through them before anything else, so `Entry` in a
      # file under `use Ledger::Entry` is `::Ledger::Entry`, and the same spelling in a file without one is not.
      # {Comparator} reads names as spelled, so each member is rewritten with every name a clause imports written
      # absolutely before the two declarations are compared, in its types and in the class names of its
      # `rigor:v1:` payloads alike.
      #
      # A single clause (`use Ledger::Entry`, `use Ledger::Entry as E`) is resolved exactly: it needs nothing but
      # the clause. A wildcard (`use Ledger::*`) imports whatever the whole environment declares under its
      # namespace, and that is not one of the comparison's inputs (it must not depend on which files the run was
      # given), so in a file with a wildcard every relative name is uncertain — a later wildcard can also re-bind a
      # name an earlier single clause imported — and {#member} answers nil. A payload quoting a literal, which this
      # does not tokenize, is uncertain too.
      class Imports
        # A class name a `rigor:v1:` payload spells: not inside a word, not after `::` or `:` (a symbol), not after a
        # sigil. The same reading as `SigGen::InlineImports`.
        PAYLOAD_NAME = /(?<![\w:@$])(?:::)?[A-Z]\w*(?:::[A-Z]\w*)*/
        PAYLOAD_PREFIX = "rigor:v1:"
        private_constant :PAYLOAD_NAME, :PAYLOAD_PREFIX

        # The imports of a parsed source, or nil when it has no `use` clause (its members are compared as written).
        def self.of(directives)
          clauses = directives.grep(::RBS::AST::Directives::Use).flat_map(&:clauses)
          clauses.empty? ? nil : new(clauses)
        end

        # `member` as the source's imports read it: itself when they change nothing, a copy with the imported
        # names written absolutely, or nil when some name's meaning depends on a wildcard. `imports` nil is a
        # source without a `use`.
        def self.member(imports, member)
          imports.nil? ? member : imports.member(member)
        end

        # Whether two sources carry the same `use` clauses, in the same order. Their names then resolve alike, so the
        # two members are compared as written: `rbs-inline --output` copies a file's `use` lines into the `.rbs` it
        # writes, wildcards included, and reading those through a wildcard would leave every such pair undecided.
        def self.same?(left, right)
          !left.nil? && !right.nil? && left.key == right.key
        end

        # The clauses as written, in order.
        attr_reader :key

        def initialize(clauses)
          @key = clauses.map { |clause| clause_key(clause) }.freeze
          @wildcard = clauses.any?(::RBS::AST::Directives::Use::WildcardClause)
          @map = ::RBS::Environment::UseMap.new(table: ::RBS::Environment::UseMap::Table.new)
          clauses.each { |clause| @map.build_map(clause) unless @wildcard }
        end

        def member(member)
          catch(:uncertain) { rewrite(member) }
        end

        private

        def clause_key(clause)
          case clause
          when ::RBS::AST::Directives::Use::WildcardClause then "#{clause.namespace}*"
          else "#{clause.type_name} as #{clause.new_name || clause.type_name.name}"
          end
        end

        # An alias compares by its old name, so it is not rewritten. A mixin is rewritten in its name and
        # arguments, because {MemberConsistency.member_keys} keys it by them: the same spelling under
        # different imports is a different module, and an uncertain name leaves the member undecided (#3863).
        def rewrite(member)
          case member
          when ::RBS::AST::Members::MethodDefinition then method_definition(member)
          when ::RBS::AST::Members::AttrReader, ::RBS::AST::Members::AttrWriter, ::RBS::AST::Members::AttrAccessor
            member.update(type: type(member.type), annotations: annotations(member.annotations))
          when ::RBS::AST::Members::InstanceVariable, ::RBS::AST::Members::ClassInstanceVariable
            member.class.new(name: member.name, type: type(member.type), location: member.location,
                             comment: member.comment)
          when ::RBS::AST::Members::Include, ::RBS::AST::Members::Extend, ::RBS::AST::Members::Prepend
            member.class.new(name: name(member.name), args: member.args.map { |arg| type(arg) },
                             annotations: member.annotations, location: member.location, comment: member.comment)
          else member
          end
        end

        def method_definition(member)
          overloads = member.overloads.map do |overload|
            overload.update(method_type: method_type(overload.method_type),
                            annotations: annotations(overload.annotations))
          end
          member.update(overloads: overloads, annotations: annotations(member.annotations))
        end

        def method_type(method_type)
          method_type.map_type_bound { |bound| type(bound) }.map_type { |inner| type(inner) }
        end

        def type(type)
          type.map_type_name { |name, _location, _type| name(name) }
        end

        def annotations(list)
          list.map do |annotation|
            string = annotation(annotation.string)
            string == annotation.string ? annotation : ::RBS::AST::Annotation.new(string: string, location: nil)
          end
        end

        def annotation(string)
          return string unless string.start_with?(PAYLOAD_PREFIX)

          body = string.delete_prefix(PAYLOAD_PREFIX)
          throw :uncertain, nil if body.match?(/["'`]/) && body.match?(PAYLOAD_NAME)

          PAYLOAD_PREFIX + body.gsub(PAYLOAD_NAME) { |spelling| name(::RBS::TypeName.parse(spelling)).to_s }
        end

        def name(type_name)
          return type_name if type_name.absolute?

          throw :uncertain, nil if @wildcard

          @map.resolve(type_name)
        end
      end
    end
  end
end
