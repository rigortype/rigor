# frozen_string_literal: true

require_relative "extrbs_comments/payload"
require_relative "extrbs_comments/name_scope"
require_relative "extrbs_comments/method_type_text"
require_relative "extrbs_comments/member_rewrite"
require_relative "extrbs_comments/unattached"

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

        # True when some `@extrbs` line in the file reads as one of the forms the tag takes, so a file whose only
        # annotation is one is synthesized ({Synthesizer#annotated?}). As for `@rbs`, a line that does not read
        # (prose that happens to open with the tag) does not opt a file in.
        def present?(prism_comments)
          prism_comments.any? do |comment|
            match = TAG.match(comment.location.slice)
            match && match[:space] == " " && readable_form?(comment)
          end
        end

        def readable_form?(comment)
          annotation = reparse(comment.location, ["# @rbs#{comment.location.slice.delete_prefix(NORMATIVE)}"])
          case annotation
          when ::RBS::Inline::AST::Annotations::VarType, ::RBS::Inline::AST::Annotations::ReturnType
            annotation.source.string.match?(/:\s*\S/)
          when ::RBS::Inline::AST::Annotations::Method, ::RBS::Inline::AST::Annotations::RBSAnnotation
            true
          else
            false
          end
        end

        # Applies every `@extrbs` line in the comment blocks of `decls` to the gem's annotation lists, in place,
        # and returns the WD12 notices for every `@extrbs` line in `prism_result` that was not read.
        def apply!(decls, prism_result)
          notices = []
          read = {}
          declared = declared_names(decls)
          each_commented_node(decls) do |node, nesting, variables|
            tags = node.comments.comments.select { |comment| TAG.match?(comment.location.slice) }
            next if tags.empty?

            tags.each { |comment| read[comment.location.start_offset] = true }
            unless node.is_a?(::RBS::Inline::AST::Members::RubyDef)
              notices.concat(tags.map { |comment| not_on_a_method_notice(comment) })
              next
            end

            names = NameScope.new(nesting: nesting, declared: declared, variables: variables)
            notices.concat(MemberRewrite.new(node, names).apply(node.comments.comments))
          end
          notices + Unattached.new(prism_result, read).notices
        end

        # Yields each node carrying a comment block, with the absolute names of its enclosing declarations
        # (outermost first) and the type parameters they declare.
        def each_commented_node(nodes, nesting = [], variables = [], &)
          nodes.each do |node|
            comments = node.respond_to?(:comments) ? node.comments : nil
            yield node, nesting, variables if comments.is_a?(::RBS::Inline::AnnotationParser::ParsingResult)
            next unless node.respond_to?(:members)

            name = declaration_name(node, nesting)
            inner_nesting = name ? nesting + [name] : nesting
            params = node.respond_to?(:type_params) ? node.type_params.map(&:name) : []
            each_commented_node(node.members, inner_nesting, variables + params, &)
          end
        end

        def declared_names(nodes, nesting = [], names = Set.new)
          nodes.each do |node|
            next unless node.respond_to?(:members)

            name = declaration_name(node, nesting)
            names << name if name
            declared_names(node.members, name ? nesting + [name] : nesting, names)
          end
          names
        end

        # The absolute name a `class` / `module` declaration declares, as RBS reads it: a leading `::` is
        # absolute, anything else nests under the enclosing declaration.
        def declaration_name(node, nesting)
          written = if node.respond_to?(:class_name) then node.class_name
                    elsif node.respond_to?(:module_name) then node.module_name
                    end
          return nil if written.nil?
          return written.to_s.delete_prefix("::") if written.absolute?

          [nesting.last, written.to_s].compact.join("::")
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
        rescue ::StandardError
          # The gem's parser raises on some shapes (`@rbs self: …`). Such a line reads as no form at all, and is
          # reported as one, rather than failing the whole file's synthesis.
          nil
        end
      end
    end
  end
end
