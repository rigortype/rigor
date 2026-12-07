# frozen_string_literal: true

require "rbs"

require_relative "../configuration"
require_relative "../rbs_extended"

module Rigor
  module SigGen
    # The methods the inline reader declares for each analysed file (ADR-112 WD4): what `# @rbs` / `#:` in a
    # `.rb` file says, member by member, as `rigor sig-gen` needs it to copy that declaration into `sig/`.
    #
    # Read from the RBS the `rigor-rbs-inline` synthesizer contributed (`RbsLoader#virtual_rbs`), not from the
    # built environment. The environment is the wrong witness twice over: once `sig/` declares a member, the
    # loader stands one of the two down before the build (ADR-112 WD5), so the declaration a stale `sig/` copy
    # should be compared against may no longer be there to read; and a member's origin is only recoverable off
    # its location, which the ADR-54 environment cache does not keep. The synthesized text is the loader's input,
    # identical on every run.
    #
    # A member the synthesizer marks `rigor:v1:inferred-signature` is in the text only because rbs-inline
    # declares every `def` of a file it reads: the author annotated nothing on it, so it is present here
    # ({#lookup} finds it, which is what `sig_gen.inline_declared: skip` needs) but not {Member#declared?}.
    class InlineDeclarations
      # One inline-declared method.
      #
      # - `method_types` — the declared overloads, names as written and unresolved.
      # - `annotations` — the annotation strings the author wrote on the member (`deprecated` for
      #   `%a{deprecated}`), without the synthesizer's own `rigor:v1:inferred-*` markers.
      # - `return_inferred` — the author declared the parameters and not the return: rbs-inline defaulted it,
      #   and the synthesizer marked it `rigor:v1:inferred-return`.
      # - `signature_inferred` — every type slot defaulted; the author said nothing about this member.
      # - `attr_line` — for an attribute, the member in RBS's own `attr_*` spelling (`attr_reader name: String`),
      #   which is what replaces an `attr_*` declaration in `sig/` under `--overwrite`; nil for a `def`.
      # - `not_read` — the reader dropped an annotation the author wrote on it (`rigor:v1:annotation-not-read`).
      Member = Data.define(:method_types, :annotations, :return_inferred, :signature_inferred, :attr_line,
                           :not_read) do
        def declared?
          !signature_inferred
        end

        # The member's annotations as RBS lines, each in a delimiter its content does not close.
        def annotation_lines
          annotations.filter_map { |string| InlineDeclarations.annotation_line(string) }
        end
      end

      # The synthesizer channel this index reads; another plugin's virtual RBS is not an inline declaration.
      SYNTHESIZER_ID = Configuration::AUTOWIRED_RBS_INLINE_ID
      private_constant :SYNTHESIZER_ID

      MARKERS = [RbsExtended::INFERRED_RETURN_DIRECTIVE, RbsExtended::INFERRED_SIGNATURE_DIRECTIVE,
                 RbsExtended::ANNOTATION_NOT_READ_DIRECTIVE].freeze
      private_constant :MARKERS

      # rbs lexes `%a` with each of these pairs, up to the first matching closer and with no escape
      # (`rbs/src/lexer.re`), so an annotation is spelled in the first pair its content does not close.
      ANNOTATION_DELIMITERS = Ractor.make_shareable([%w[{ }], %w[( )], %w[[ ]], %w[< >], %w[| |]])
      private_constant :ANNOTATION_DELIMITERS

      def self.annotation_line(string)
        pair = ANNOTATION_DELIMITERS.find { |_open, close| !string.include?(close) }
        pair && "%a#{pair[0]}#{string}#{pair[1]}"
      end

      # Fail-soft: an environment with no loader, or a loader this index cannot read, declares nothing inline,
      # which is the answer for a project without the plugin.
      def self.build(environment)
        loader = environment&.rbs_loader
        return new([]) unless loader.respond_to?(:virtual_rbs)

        # The built env, which {RbsExtended::PayloadNames} reads for the same purpose: the names a wildcard
        # import (`use Ledger::*`) brings in.
        new(loader.virtual_rbs, rbs_env: -> { loader.payload_names_state[:env] })
      rescue StandardError
        new([])
      end

      # @param rbs_env — a callable answering the built `RBS::Environment`, called only for a file whose `use`
      #   directives include a wildcard, whose imports depend on the names the env declares.
      def initialize(virtual_rbs, rbs_env: nil)
        @by_path = {}
        @generic_classes = {}
        @not_read_classes = {}
        @rbs_env = rbs_env
        virtual_rbs.each do |name, content|
          prefix, plugin_id, path = name.to_s.split(":", 3)
          next unless prefix == "virtual" && plugin_id == SYNTHESIZER_ID && path

          directives, decls = parse(content.to_s)
          next if decls.nil?

          imports = Imports.new(directives, -> { use_table })
          table = (@by_path[path] ||= {})
          not_read = (@not_read_classes[path] ||= Set.new)
          each_member(decls, [], not_read) { |class_name, member| record(table, class_name, member, imports) }
        end
        @by_path.freeze
        @generic_classes.freeze
        @not_read_classes.freeze
      end

      # ADR-141 WD3 — whether the reader dropped an annotation the author wrote on this member, or marks its whole
      # class not read (a stood-down file; a member guard 1 dropped with its annotation). sig-gen writes nothing
      # then: what it would infer is not what the author wrote.
      def not_read?(path, class_name, method_name, kind)
        return true if @not_read_classes[path.to_s]&.include?(class_name)

        lookup(path, class_name, method_name, kind)&.not_read || false
      end

      # `{ class name => [type parameter names] }` for the classes and modules an inline declaration gives type
      # parameters (`# @rbs generic T`). sig-gen does not write a class's type parameters, and a `sig/` header
      # without them makes rbs reject the class (`GenericParameterMismatchError`), so the generator writes nothing
      # that would open one of these, nor members into a `sig/` declaration that names the parameters otherwise.
      attr_reader :generic_classes

      # @return the inline declaration of `class_name`'s `method_name` on the `kind` side, declared in the file
      #   at `path` — or nil.
      def lookup(path, class_name, method_name, kind)
        @by_path.dig(path.to_s, [class_name, method_name, kind])
      end

      private

      def parse(content)
        return nil if content.empty? || !content.valid_encoding?

        _buffer, directives, decls = ::RBS::Parser.parse_signature(content)
        [directives, decls]
      rescue ::RBS::BaseError
        nil
      end

      # The `UseMap::Table` of the names the built env declares, for a wildcard import; empty without an env, so a
      # wildcard then imports nothing and its names are written as the file wrote them.
      def use_table
        @use_table ||= ::RBS::Environment::UseMap::Table.new.tap do |table|
          env = begin
            @rbs_env&.call
          rescue StandardError
            nil
          end
          if env
            [env.class_decls, env.class_alias_decls, env.type_alias_decls, env.interface_decls].each do |decls|
              table.known_types.merge(decls.keys)
            end
          end
          table.compute_children
        end
      end

      def each_member(decls, prefix, not_read, &block)
        decls.each do |decl|
          next unless decl.is_a?(::RBS::AST::Declarations::Class) || decl.is_a?(::RBS::AST::Declarations::Module)

          inner = ::Rigor::Environment::RbsLoader.declared_class_path(decl, prefix)
          @generic_classes[inner.join("::")] ||= decl.type_params.map(&:name) unless decl.type_params.empty?
          not_read << inner.join("::") if not_read_annotation?(decl.annotations)
          decl.members.each { |member| block.call(inner.join("::"), member) }
          each_member(decl.members, inner, not_read, &block)
        end
      end

      def not_read_annotation?(annotations)
        annotations.any? { |annotation| annotation.string.to_s.strip == RbsExtended::ANNOTATION_NOT_READ_DIRECTIVE }
      end

      def record(table, class_name, member, imports)
        method_entries(member).each do |method_name, kind, method_types|
          table[[class_name, method_name, kind]] ||= build_member(member, method_types, imports)
        end
      end

      # `[method_name, kind, method_types]` per method a member defines, mirroring what the RBS definition
      # builder files it under: an attribute is its reader and / or writer, `def self?.x` is both sides. An
      # `overloading?` member (`def x: ... | ...`) composes with another declaration rather than being one,
      # and an alias declares no signature of its own, so neither is recorded.
      def method_entries(member)
        case member
        when ::RBS::AST::Members::MethodDefinition then definition_entries(member)
        when ::RBS::AST::Members::AttrReader then [reader_entry(member)]
        when ::RBS::AST::Members::AttrWriter then [writer_entry(member)]
        when ::RBS::AST::Members::AttrAccessor then [reader_entry(member), writer_entry(member)]
        else []
        end
      end

      def definition_entries(member)
        return [] if member.overloading?

        types = member.overloads.map(&:method_type)
        kinds = member.kind == :singleton_instance ? %i[instance singleton] : [member.kind]
        kinds.map { |kind| [member.name, kind, types] }
      end

      def reader_entry(member)
        [member.name, member.kind, [::RBS::Parser.parse_method_type("() -> #{member.type}")]]
      end

      def writer_entry(member)
        [:"#{member.name}=", member.kind, [::RBS::Parser.parse_method_type("(#{member.type}) -> #{member.type}")]]
      end

      ATTR_KEYWORDS = {
        ::RBS::AST::Members::AttrReader => "attr_reader",
        ::RBS::AST::Members::AttrWriter => "attr_writer",
        ::RBS::AST::Members::AttrAccessor => "attr_accessor"
      }.freeze
      private_constant :ATTR_KEYWORDS

      def attr_line(member, imports)
        keyword = ATTR_KEYWORDS[member.class]
        return nil if keyword.nil?

        "#{keyword} #{'self.' if member.kind == :singleton}#{member.name}: #{imports.type(member.type)}"
      end

      def build_member(member, method_types, imports)
        strings = member.annotations.map { |annotation| annotation.string.to_s.strip }
        Member.new(
          method_types: method_types.map { |method_type| imports.method_type(method_type) }.freeze,
          annotations: (strings - MARKERS).freeze,
          return_inferred: strings.include?(RbsExtended::INFERRED_RETURN_DIRECTIVE),
          signature_inferred: strings.include?(RbsExtended::INFERRED_SIGNATURE_DIRECTIVE),
          attr_line: attr_line(member, imports),
          not_read: strings.include?(RbsExtended::ANNOTATION_NOT_READ_DIRECTIVE)
        )
      end

      # ADR-141 (#2542) — the `use` directives heading one file's inline RBS (`# @rbs use Ledger::Entry`). A
      # declaration is copied into `sig/`, where the file's imports do not reach, so each name an import resolves
      # is written as the absolute name RBS resolves it to (`Entry` -> `::Ledger::Entry`), and every other name as
      # written. A wildcard over a namespace nothing declares imports nothing, as the loader reads it.
      class Imports
        def initialize(directives, table)
          clauses = directives.grep(::RBS::AST::Directives::Use).flat_map(&:clauses)
          @map = clauses.empty? ? nil : build(clauses, table)
        end

        def method_type(method_type)
          return method_type if @map.nil?

          method_type.map_type_bound { |bound| type(bound) }.map_type { |inner| type(inner) }
        end

        def type(type)
          return type if @map.nil?

          type.map_type_name { |name, _location, _type| @map.resolve(name) }
        end

        private

        def build(clauses, table)
          wildcard = clauses.any?(::RBS::AST::Directives::Use::WildcardClause)
          map = ::RBS::Environment::UseMap.new(table: wildcard ? table.call : ::RBS::Environment::UseMap::Table.new)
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
end
