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
          @clauses = clauses.freeze
          @wildcard = clauses.any?(::RBS::AST::Directives::Use::WildcardClause)
          @map = ::RBS::Environment::UseMap.new(table: ::RBS::Environment::UseMap::Table.new)
          clauses.each { |clause| @map.build_map(clause) unless @wildcard }
        end

        def member(member)
          catch(:uncertain) { rewrite(member) }
        end

        # Every absolute name a `name` as written in this source may read as (issue #3863), with
        # UseMap's rules applied: a later single binding the head drops every earlier clause's reading
        # for that head, and any single binding the head drops all nesting readings. A name a wildcard
        # leaves uncertain is uncertain precisely because this set is not a singleton; a certain name
        # outside it cannot be the same module, however its last segment coincides. An absolute
        # spelling reads as itself only.
        def possible_names(name, nesting = [])
          spelling = name.to_s
          return [spelling] if spelling.start_with?("::")

          readings = clause_readings(spelling)
          # A single clause binding the head settles the spelling against the lexical nesting too:
          # imports always win over nesting lookup, so no nesting reading survives one.
          readings.concat(nesting_readings(spelling, nesting)) unless single_binds_head?(spelling.split("::", 2).first)
          readings.uniq
        end

        private

        # The absolute readings this source's clauses give a relative spelling: a wildcard's namespace
        # over the whole spelling, or a single clause's import when it binds the spelling's head
        # segment — each dropped when a later single clause binds the head instead, since UseMap is
        # last-wins and the later single settles the head against every earlier clause. Names are
        # absolutized idempotently: a clause written `::Ledger::Entry` is already absolute.
        def clause_readings(spelling)
          head = spelling.split("::", 2).first
          @clauses.each_with_index.flat_map do |clause, index|
            next [] if later_single_binds?(index, head)

            case clause
            when ::RBS::AST::Directives::Use::WildcardClause then [wildcard_reading(clause, spelling)]
            else single_reading(clause, spelling, head)
            end
          end
        end

        # Whether any single clause binds `head` (an alias counts under its alias name).
        def single_binds_head?(head)
          @clauses.any? do |clause|
            !clause.is_a?(::RBS::AST::Directives::Use::WildcardClause) &&
              (clause.new_name || clause.type_name.name).to_s == head
          end
        end

        def wildcard_reading(clause, spelling)
          namespace = clause.namespace.to_s.sub(/\A::/, "").sub(/::\z/, "")
          "::#{namespace}::#{spelling}"
        end

        def single_reading(clause, spelling, head)
          bound = (clause.new_name || clause.type_name.name).to_s
          return [] unless bound == head

          absolute = "::#{clause.type_name.to_s.sub(/\A::/, '')}"
          _head, rest = spelling.split("::", 2)
          rest ? ["#{absolute}::#{rest}"] : [absolute]
        end

        # Whether a single clause after position `index` binds `head`, settling it against every
        # earlier clause (wildcard or single).
        def later_single_binds?(index, head)
          @clauses.each_with_index.any? do |clause, other|
            other > index && !clause.is_a?(::RBS::AST::Directives::Use::WildcardClause) &&
              (clause.new_name || clause.type_name.name).to_s == head
          end
        end

        # The readings the declaration nesting gives a spelling: each accumulated whole part as a
        # prefix (`module A; class C` reaches `::A::Entry`; a compact `class A::C` is one part and
        # never reaches `::A::Entry`, matching how RBS resolves through it). A `::`-leading part
        # starts its own accumulation from the top level, but the outer prefixes accumulated before
        # it stay readings — RBS keeps searching them after the absolute declaration (`module A;
        # module ::Abs` reaches both `::A::Entry` and `::Abs::Entry`). `nesting` arrives as a
        # `/`-joined String or as an Array of written names.
        def nesting_readings(spelling, nesting)
          parts = nesting.is_a?(String) ? nesting.split("/") : Array(nesting)
          segments = []
          prefixes = [[]]
          parts.each do |part|
            part = part.to_s
            segments = if part.start_with?("::")
                         part.sub(/\A::/, "").split("::")
                       else
                         segments + [part]
                       end
            prefixes << segments.dup
          end
          prefixes.map { |prefix| "::#{(prefix + [spelling]).join('::')}" }
        end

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
