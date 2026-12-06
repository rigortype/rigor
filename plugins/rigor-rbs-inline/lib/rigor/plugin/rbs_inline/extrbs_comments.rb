# frozen_string_literal: true

require_relative "extrbs_comments/payload"
require_relative "extrbs_comments/method_type_text"
require_relative "extrbs_comments/member_rewrite"

module Rigor
  module Plugin
    class RbsInline < Base
      # ADR-112 WD1–WD2 (issue #1073) — `# @extrbs` comment lines, read as a type source.
      #
      # An `@extrbs` line has the forms an `@rbs` line has (`name: T`, `return: T`, a method type `(T) -> U`,
      # `%a{…}`), and a type position may use the `rigor:v1:` payload grammar. Each fact attaches to the
      # synthesized member as the `%a{rigor:v1:…}` annotation that says the same thing in RBS::Extended, so the
      # engine reads it through `RBS::Definition::Method#annotations` exactly as it reads one written in `.rbs`.
      #
      # Tag boundaries and item splitting are the gem's: an `@extrbs` line, and the deeper-indented lines the
      # gem's `AnnotationParser` continues it with, are re-read as the `@rbs` comment they would be with the tag
      # renamed, on the same line and column. Only a type position is read by Rigor
      # ({Builtins::ImportedRefinements}); ADR-32 records that exception.
      #
      # The comment is never read as anything else. A line Rigor cannot read contributes nothing and is
      # reported under ADR-32 WD12 (`source-rbs-annotation-not-honoured`), never turned into a type.
      module ExtrbsComments
        module_function

        # The tag as written, with the whitespace between `#` and `@extrbs`. `@extrbs!` and `@extrbs-x` are other
        # words and do not match.
        TAG = /\A#(?<space>\s*)@extrbs(?=\s|\z)/

        # The normative spelling (WD2): one space between `#` and the tag.
        NORMATIVE = "# @extrbs"

        # True when any comment in the file is an `@extrbs` line, so a file whose only annotation is one is
        # synthesized at all ({Synthesizer#annotated?}).
        def present?(prism_comments)
          prism_comments.any? { |comment| TAG.match?(comment.location.slice) }
        end

        # Applies every `@extrbs` line in the comment blocks of `decls` to the gem's annotation lists, in place,
        # and returns the WD12 notices for every `@extrbs` line in `prism_comments` that was not read.
        def apply!(decls, prism_comments)
          notices = []
          read = {}
          each_commented_node(decls) do |node|
            tags = node.comments.comments.select { |comment| TAG.match?(comment.location.slice) }
            next if tags.empty?

            tags.each { |comment| read[comment.location.start_offset] = true }
            unless node.is_a?(::RBS::Inline::AST::Members::RubyDef)
              notices.concat(tags.map { |comment| not_on_a_method_notice(comment) })
              next
            end

            notices.concat(MemberRewrite.new(node).apply(node.comments.comments))
          end
          notices + unattached_notices(prism_comments, read)
        end

        def each_commented_node(nodes, &)
          nodes.each do |node|
            comments = node.respond_to?(:comments) ? node.comments : nil
            yield node if comments.is_a?(::RBS::Inline::AnnotationParser::ParsingResult)
            each_commented_node(node.members, &) if node.respond_to?(:members)
          end
        end

        def unattached_notices(prism_comments, read)
          prism_comments.filter_map do |comment|
            next unless TAG.match?(comment.location.slice)
            next if read[comment.location.start_offset]

            notice(comment, "is not in the comment block of a method definition, so nothing reads it")
          end
        end

        def not_on_a_method_notice(comment)
          notice(comment, "is above a declaration that is not a method definition; `@extrbs` is read on a `def` " \
                          "only, so nothing was applied")
        end

        # A WD12 notice naming the line and the text. `reason` completes "an `@extrbs` annotation on line N (…) …".
        def notice(comment, reason)
          line = comment.location.start_line
          text = comment.location.slice.strip
          "an `@extrbs` annotation on line #{line} (`#{text}`) #{reason}. See " \
            "docs/manual/16-rbs-extended-annotations.md for the forms Rigor reads."
        end

        # Reads `lines` (full comment lines, each starting with `#`) through the gem's `AnnotationParser` as if
        # they stood where `location` does, and returns the first paragraph it yields: an annotation, a
        # `CommentLines`, or `nil`.
        def reparse(location, lines)
          indent = " " * location.start_column
          padding = "\n" * (location.start_line - 1)
          source = "#{padding}#{lines.map { |line| "#{indent}#{line}" }.join("\n")}\n"
          results = ::RBS::Inline::AnnotationParser.parse(::Prism.parse(source).comments)
          results.first&.annotations&.first
        end
      end
    end
  end
end
