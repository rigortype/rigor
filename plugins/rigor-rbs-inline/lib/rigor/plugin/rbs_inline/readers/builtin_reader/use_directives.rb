# frozen_string_literal: true

module Rigor
  module Plugin
    class RbsInline < Base
      module Readers
        class BuiltinReader
          # ADR-141 WD7 amendment (#2542) — `# @rbs use …`, RBS's file-scoped `use` directive written in a comment,
          # read the way the `rbs-inline` gem 0.14.0 reads it, with none of the gem's code. `RBS::InlineParser`
          # reports the tag as a syntax error and drops it; this reads it from the comment text and gives the
          # equivalent `RBS::AST::Directives::Use`, which {BuiltinReader} writes at the top of the file's RBS as the
          # gem's `Writer#write` does, so a short name an annotation writes resolves through it.
          #
          # Where it looks, as the gem's `AnnotationParser` does: every comment, own-line or trailing, at any depth,
          # grouped into runs of consecutive lines at one column, each run split into paragraphs at the lines that
          # open an annotation (`#:`, `#[`, `#` + any spacing + `@rbs`). An `@rbs use` paragraph is its tag line and
          # the lines below it indented past the tag's `@`, so a clause list may continue on the next line. A tag
          # line that is itself the continuation of an annotation above it is not a tag, there or here.
          #
          # What it reads is a strict subset of the gem's grammar: comma-separated clauses, each `Name`, `Name as
          # Alias` (the two names of one kind: a class or constant name, a type alias name, or an interface name),
          # or `Namespace::*`, with an optional leading `::`. The gem stops at the first token after a clause that
          # cannot continue the list and ignores the rest (` -- note`, `--note`, ` # remark`); so does this, at the
          # first space followed by a character no clause or separator holds. A paragraph that is not that (a trailing
          # comma, spacing inside a name, a clause the gem reads as something RBS does not parse) is {#unreadable}:
          # which names it would import is unknown.
          class UseDirectives
            # The tag: `@rbs use` with no `:` after the keyword, which makes it the parameter `use` (`# @rbs use:
            # Symbol`). `::` is no colon: the gem reads `@rbs use::Foo` as the clause `::Foo`.
            TAG = /\A#(?<indent>\s*)@rbs\s+use\b(?!\s*:(?!:))(?<rest>.*)\z/m
            # A line that opens an annotation paragraph in the gem (`AnnotationParser#annotation_comment?`).
            OPENER = /\A#(?<indent>\s*)@rbs(?:\b|!)/

            NAMESPACE = /(?:::)?(?:[A-Z]\w*::)*/
            CLASS_NAME = /[A-Z]\w*/
            ALIAS_NAME = /(?:[a-z]\w*|_(?![A-Z])\w*)/
            INTERFACE_NAME = /_[A-Z]\w*/
            CLAUSE = /
              \A(?:
                #{NAMESPACE}(?:
                  #{CLASS_NAME}(?:\s+as\s+#{CLASS_NAME})? |
                  #{INTERFACE_NAME}(?:\s+as\s+#{INTERFACE_NAME})? |
                  #{ALIAS_NAME}(?:\s+as\s+#{ALIAS_NAME})?
                ) |
                (?:::|(?:::)?(?:[A-Z]\w*::)+)\*
              )\z
            /x
            # What the gem ignores after the clause list: from a space before a character no clause holds.
            TAIL = /\s[^\w:,*\s].*\z/m
            private_constant :OPENER, :NAMESPACE, :CLASS_NAME, :ALIAS_NAME, :INTERFACE_NAME, :CLAUSE, :TAIL

            # @param comments — the file's `Prism::Comment`s.
            def initialize(comments)
              @directives = []
              @lines = Set.new
              @unreadable = nil
              paragraphs(comments).each { |paragraph| read(paragraph) }
              @directives.freeze
              @lines.freeze
              freeze
            end

            # The `RBS::AST::Directives::Use` per readable tag, in source order.
            attr_reader :directives

            # The lines of the readable tags and their continuations, whose upstream diagnostic is no notice.
            attr_reader :lines

            # `[line, text]` of the first tag this cannot read, or nil.
            attr_reader :unreadable

            private

            def read(paragraph)
              first = paragraph.first.location
              return unless TAG.match?(first.slice)

              directive = directive_of(paragraph)
              if directive
                @directives << directive
                paragraph.each { |comment| @lines << comment.location.start_line }
              else
                @unreadable ||= [first.start_line, first.slice.strip]
              end
            end

            # The tag's clause text, the tag line's after `use` then each continuation line's after `#`, as one
            # `use` directive, or nil when a clause is not one {CLAUSE} reads or RBS does not parse the result.
            def directive_of(paragraph)
              text = ([TAG.match(paragraph.first.location.slice)[:rest]] +
                      paragraph.drop(1).map { |comment| comment.location.slice.delete_prefix("#") }).join(" ")
              clauses = text.sub(TAIL, "").split(",", -1).map(&:strip)
              return nil if clauses.empty? || !clauses.all? { |clause| CLAUSE.match?(clause) }

              _, directives, = ::RBS::Parser.parse_signature("use #{clauses.join(', ')}\n")
              directives.first
            rescue ::RBS::BaseError
              nil
            end

            # The gem's paragraphs: runs of comments on consecutive lines at one column, each after the first alone on
            # its line (`AnnotationParser::ParsingResult#add_comment`), split where an annotation opens.
            def paragraphs(comments)
              runs(comments).flat_map { |run| split(run) }
            end

            def runs(comments)
              comments.each_with_object([]) do |comment, runs|
                last = runs.last&.last
                if last && consecutive?(last, comment)
                  runs.last << comment
                else
                  runs << [comment]
                end
              end
            end

            def consecutive?(last, comment)
              last.location.end_line + 1 == comment.location.start_line &&
                last.location.start_column == comment.location.start_column &&
                comment.location.start_line_slice[0, comment.location.start_column].strip.empty?
            end

            # `AnnotationParser#yield_paragraph` / `#yield_annotation`: an annotation is its opening line and the lines
            # below it indented past its offset; an `@rbs` one also spans blank `#` lines that a continuation follows.
            # Only annotation paragraphs are returned; prose is no tag.
            def split(run)
              found = []
              index = 0
              while index < run.size
                offset, blanks = opener_offset(run[index].location.slice)
                if offset.nil?
                  index += 1
                  next
                end

                last = continuation_end(run, index, offset, blanks)
                found << run[index..last]
                index = last + 1
              end
              found
            end

            # The offset past which a line continues the annotation the line opens, and whether blank lines may sit
            # inside it; nil when the line opens none.
            def opener_offset(text)
              return [1, false] if text.start_with?("#:", "#[")

              match = OPENER.match(text)
              match && [match[:indent].size + 1, true]
            end

            def continuation_end(run, index, offset, blanks)
              last = index
              cursor = index + 1
              while cursor < run.size
                position = run[cursor].location.slice.index(/\S/, 1)
                if position.nil?
                  break unless blanks

                  cursor += 1
                elsif position > offset
                  last = cursor
                  cursor += 1
                else
                  break
                end
              end
              last
            end
          end
        end
      end
    end
  end
end
