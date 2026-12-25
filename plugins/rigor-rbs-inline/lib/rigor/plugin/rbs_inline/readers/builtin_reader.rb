# frozen_string_literal: true

require "prism"
require "rigor/source/project_parse"
require "stringio"
require_relative "builtin_reader/scope_index"
require_relative "builtin_reader/data_like"
require_relative "builtin_reader/converter"
require_relative "builtin_reader/extrbs_lines"
require_relative "builtin_reader/use_directives"
require_relative "builtin_reader/utf8_source"

module Rigor
  module Plugin
    class RbsInline < Base
      module Readers
        # ADR-141 WD2 — the reader that runs the `RBS::InlineParser` shipped in `rbs` 4.1 and newer, selected by
        # `reader: builtin`. It converts the parser's declarations to standard `RBS::AST::*` nodes ({Converter}, which
        # applies the WD3 guards), renders them with `RBS::Writer`, and returns {Synthesizer}'s contract, so every
        # consumer downstream reads the same text-shaped contribution the gem reader produces.
        #
        # It reads no RubyGems state (a plugin builds and runs inside a Ractor that may not touch it) and references no
        # `RBS::AST::Ruby` constant at load time, so this file loads on an `rbs` that predates the inline parser.
        class BuiltinReader
          # `# rbs_inline: enabled` / `# rbs_inline: disabled`, copied from rbs-inline 0.14.0's
          # `lib/rbs/inline/parser.rb` (`Parser.parse`, lines 71–72) so both readers honour the same comment.
          ENABLED_MAGIC_COMMENT = /\A# rbs_inline: enabled\R?\z/
          DISABLED_MAGIC_COMMENT = /\A# rbs_inline: disabled\R?\z/

          # The presence gate: a file none of whose comments matches this is not parsed, because nothing below can act
          # on it. Each source of a declaration, notice or diagnostic starts at a comment of one of these shapes:
          # - `RBS::InlineParser` (rbs 4.1.0 and 4.2.0, `RBS::AST::Ruby::CommentBlock`): a leading annotation is a
          #   comment starting `#:` or whose text after a one- or two-byte `#`/`# ` prefix starts `@rbs`
          #   (`#leading_annotation?`), and a trailing one starts `#:` or `#[` (`#trailing_annotation`). Every
          #   diagnostic that is not {STRUCTURAL_DIAGNOSTICS} comes from one of them.
          # - {Converter} and {DataLike} read `#:` comments, {ExtrbsLines} `#` + any spacing + `@extrbs`, and
          #   {STAND_DOWN_GRAMMAR} `#` + any spacing + `@rbs`.
          # It allows any spacing after `#` before each, so it is wider than every reader. Narrow it only with the
          # parser's own triggers: a file it wrongly skips loses its annotations and notices without a word.
          ANNOTATION_CANDIDATE = /\A#\s*(?::|\[|@(?:rbs|extrbs))/

          # WD3 guard 5 — a type parameter (`@rbs generic`) or an embedded declaration (`@rbs!`) the built-in parser
          # does not read leaves a name some member uses undeclared, and that fails the build of the whole class. So
          # does a superclass (`@rbs inherits Array[String]`): without its type arguments `class Names < Array` does
          # not build, and without the tag the class would claim the superclass the code names, not the one written.
          # An import (`@rbs use Ledger::Entry`) is read ({UseDirectives}), and one it cannot read declares nothing
          # for the file ({#unreadable_use_notice}); a `use` line still matched here is one the gem reads as the
          # continuation of the annotation above it, not as an import.
          STAND_DOWN_GRAMMAR = /\A#\s*@rbs(?:!|\s+(?:generic|inherits|use)\b(?!\s*:))/

          # Upstream diagnostics that describe the code, not an annotation: a top-level `def`, `include A, B`, a
          # superclass or name that is not a constant, `attr_reader "x"`. The gem path drops the same shapes without a
          # word, and an unannotated file trips them, so they neither gate a file in nor become notices.
          STRUCTURAL_DIAGNOSTICS = %w[
            NotImplementedYet NonConstantClassName NonConstantModuleName NonConstantSuperClassName
            TopLevelMethodDefinition TopLevelAttributeDefinition NonConstantConstantDeclaration
            MixinMultipleArguments MixinNonConstantModule AttributeNonSymbolName
          ].freeze

          # ADR-141 WD5 — grammar only the `rbs-inline` gem reads, recognised on the comment line an upstream diagnostic
          # points at, and the name the notice gives it.
          GEM_ONLY_GRAMMAR = [
            [/\A#\s*@rbs\s+override\b/, "`@rbs override`"],
            [/\A#\s*@rbs\s+module-self\s+[^:\s]/, "`@rbs module-self Foo` (without the colon)"],
            [/\A#\s*@rbs\s+%a/, "an own-line `# @rbs %a{…}`"],
            [/\A#\s*@rbs\s+@\w+\s*:/, "an `# @rbs @ivar: T` in a position other than the class body"],
            [/\A#:.*\s--(?:\s|\z)/, "a `#: … -- comment` note"]
          ].map(&:freeze).freeze

          # ADR-141 WD5 — the two notices that say grammar only the gem reads was dropped, recognised again where the
          # run totals them ({Synthesizer#run_summary}). They match the text {#diagnostic_notice} and
          # {#stand_down_notice} write, which a spec ties together.
          GEM_ONLY_NOTICE = /\A(.+?) on line \d+ is grammar only the rbs-inline gem reads,/
          STAND_DOWN_NOTICE = /\Athe file uses `@rbs(!|\s+\w+)[^`]*` \(line \d+\), which the built-in inline-RBS reader/

          # The construct a notice says was dropped as grammar only the gem reads, or nil for any other notice. A
          # stood-down file is named by the tag that stood it down.
          def self.gem_only_construct(message)
            if (match = GEM_ONLY_NOTICE.match(message))
              match[1]
            elsif (match = STAND_DOWN_NOTICE.match(message))
              tag = match[1] == "!" ? "@rbs!" : "@rbs #{match[1].strip}"
              "`#{tag}` (whole file)"
            end
          end

          def initialize(require_magic_comment:)
            @require_magic_comment = require_magic_comment
            freeze
          end

          # The contract of {Synthesizer#call}.
          def call(source_file_path)
            return nil unless File.file?(source_file_path)

            source = File.read(source_file_path)
            return nil if source.empty?

            source, prism, encoding = Utf8Source.read(source, ::Rigor::Source::ProjectParse.parse(source))
            result = read(source_file_path, source, prism, encoding)
            return result unless encoding && result.is_a?(Array)

            status, text, notices = result
            [status, text, notices.map { |notice| Utf8Source.printable(notice) }]
          rescue ::StandardError => e
            # ADR-32 WD6 fail-soft, as on the gem path: an unknown upstream node ({Converter::UnknownNode}) lands here too.
            [:error, "#{e.class}: #{e.message.to_s.lines.first.to_s.strip}"]
          end

          private

          def read(path, source, prism, encoding)
            source, prism = StrayCommentBytes.scrub(source, prism)
            comments = prism.comments
            texts = comments.map { |comment| comment.location.slice }
            return nil if texts.any?(DISABLED_MAGIC_COMMENT)
            return nil if @require_magic_comment && texts.none?(ENABLED_MAGIC_COMMENT)
            # ADR-93 WD1's presence gate, before the parse: a file opted in by the magic comment is read whatever
            # its comments say.
            return nil unless @require_magic_comment || texts.any?(ANNOTATION_CANDIDATE)

            uses = UseDirectives.new(comments)
            return [:ok, "", [unreadable_use_notice(*uses.unreadable)]] if uses.unreadable

            stand_down = stand_down_notice(comments, uses)
            return skeleton(path, source, prism, stand_down, uses, encoding) if stand_down

            synthesize(path, source, prism, uses, encoding)
          end

          def synthesize(path, source, prism, uses, encoding)
            parsed = ::RBS::InlineParser.parse(::RBS::Buffer.new(name: path, content: source), prism)
            extrbs = ExtrbsLines.new(prism, parsed.declarations)
            reported = reported_diagnostics(parsed.diagnostics, prism.comments, uses.lines)
            converter = Converter.new(parsed, ScopeIndex.new(prism.value), prism.comments, extrbs,
                                      dropped_lines: reported.to_set { |line, _| line }, encoding: encoding)
            declarations = converter.call
            diagnostic_notices = reported.map(&:last)
            # ADR-112's `@extrbs` lines opt a file in (ADR-93 WD1), by the gem reader's ruling ({ExtrbsLines#present?}),
            # and so does a `@rbs use`, which the gem counts as an annotation.
            opted_in = @require_magic_comment || converter.annotated? || diagnostic_notices.any? || extrbs.present? ||
                       uses.directives.any?
            return nil unless opted_in

            rendered = render(declarations)
            notices = (diagnostic_notices + converter.notices + extrbs.notices).uniq
            return (notices.empty? ? nil : [:ok, "", notices]) if rendered.strip.empty?

            rendered = render(uses.directives + declarations)
            notices.empty? ? rendered : [:ok, rendered, notices]
          end

          # WD3 guard 5: a stood-down file reads no annotation, but still declares its classes and modules, without
          # members ({Converter}'s `skeleton:`), so that an annotation in another file that names one of them resolves
          # instead of failing the build of its own class. Each is marked not read, for `rigor sig-gen`. The file's
          # imports head it, so a short name the skeleton writes (an `@rbs inherits` type argument, a generic bound, a
          # `Data.define` member's `#:` type) resolves as it does in the file.
          def skeleton(path, source, prism, stand_down, uses, encoding)
            parsed = ::RBS::InlineParser.parse(::RBS::Buffer.new(name: path, content: source), prism)
            converter = Converter.new(parsed, ScopeIndex.new(prism.value), prism.comments,
                                      ExtrbsLines.new(prism, parsed.declarations), encoding: encoding, skeleton: true)
            declarations = converter.call
            [:ok, render(declarations.empty? ? [] : uses.directives + declarations), [stand_down]]
          end

          def render(declarations)
            out = ::StringIO.new
            ::RBS::Writer.new(out: out).write(declarations)
            out.string
          end

          def stand_down_notice(comments, uses)
            comment = comments.find do |candidate|
              STAND_DOWN_GRAMMAR.match?(candidate.location.slice) && !uses.lines.include?(candidate.location.start_line)
            end
            return nil if comment.nil?

            "the file uses `#{comment.location.slice.strip[/@rbs!?\s*\w*/]}` (line #{comment.location.start_line}), " \
              "which the built-in inline-RBS reader does not read in full; a type parameter, superclass, declaration or " \
              "imported name it leaves out would fail or misstate the whole class, so no other annotation in this file " \
              "was read. Of the file it declares its modules and classes without their members, with the type " \
              "parameters their `@rbs generic` tags write and the superclass a matching `@rbs inherits` tag names, " \
              "its `Data.define` / `Struct.new` classes, and the classes, modules, interfaces and type aliases an " \
              "`@rbs!` block declares; a class whose superclass the code writes without a matching tag, and those " \
              "`@rbs!` names, by name only, so a call on one reads as untyped. Set `reader: rbs-inline` in the " \
              "rbs-inline plugin's config to honour them."
          end

          # A `@rbs use` the reader cannot read ({UseDirectives#unreadable}) leaves unknown which names it imports, so
          # any short name in the file, a skeleton's included, could bind to another class: nothing is declared.
          def unreadable_use_notice(line, text)
            "the `@rbs use` on line #{line} (`#{text}`) is not a list of `Name`, `Name as Alias` or `Namespace::*` " \
              "clauses the built-in inline-RBS reader reads; a short name it imports could bind to another class, so " \
              "nothing in this file was read or declared. Fix the clauses, or set `reader: rbs-inline` in the " \
              "rbs-inline plugin's config if the rbs-inline gem reads them."
          end

          # ADR-32 WD12 / ADR-141 WD5 — one notice per upstream annotation diagnostic. An RDoc directive (`#:nodoc:`) is
          # rejected by the built-in parser, which leaves the method untyped, so its diagnostic is no notice; neither is
          # a structural one ({STRUCTURAL_DIAGNOSTICS}). `[line, notice]` each, so the converter marks the member the
          # dropped annotation stood on as not read.
          def reported_diagnostics(diagnostics, comments, use_lines)
            by_line = comments.to_h { |comment| [comment.location.start_line, comment.location.slice] }
            diagnostics.filter_map do |diagnostic|
              kind = diagnostic.class.name.to_s.split("::").last
              next if STRUCTURAL_DIAGNOSTICS.include?(kind)

              line = diagnostic.location.start_line
              # A `@rbs use` this reader read: upstream's syntax error on it is no dropped annotation.
              next if use_lines.include?(line)

              text = by_line[line].to_s
              next if GemReader::RDOC_DIRECTIVE_COMMENT.match?(text)

              [line, diagnostic_notice(line, text, diagnostic.message)]
            end
          end

          def diagnostic_notice(line, text, message)
            _, name = GEM_ONLY_GRAMMAR.find { |pattern, _| pattern.match?(text) }
            if name
              "#{name} on line #{line} is grammar only the rbs-inline gem reads, so the built-in inline-RBS reader " \
                "dropped it. Set `reader: rbs-inline` in the rbs-inline plugin's config to honour it."
            else
              "the inline-RBS annotation on line #{line} (`#{text.strip}`) was not read by the built-in inline-RBS " \
                "reader (#{message}) and was DROPPED. Fix the annotation, or set `reader: rbs-inline` in the " \
                "rbs-inline plugin's config if it is grammar only the gem reads."
            end
          end
        end
      end
    end
  end
end
