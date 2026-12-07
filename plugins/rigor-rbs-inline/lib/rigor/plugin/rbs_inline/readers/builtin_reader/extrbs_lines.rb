# frozen_string_literal: true

module Rigor
  module Plugin
    class RbsInline < Base
      module Readers
        class BuiltinReader
          # ADR-141 WD6 / ADR-112 WD1–WD2 — `# @extrbs` lines on the built-in reader, with the gem reader's rulings
          # ({ExtrbsComments::SlotRules}, {ExtrbsComments::OptIn}) and none of the gem's code.
          #
          # `RBS::InlineParser` reads an `@extrbs` line as prose, so this classifies it from the comment text: the tag,
          # then a head (`name:`, `return:`, `(`, `%a`) that picks the form the gem's `AnnotationParser` would read the
          # line as with the tag renamed to `@rbs`, and the deeper-indented lines that continue it. A slot is then
          # declared by re-reading `@rbs key: T` through the built-in parser's own annotation grammar and rebuilding
          # the member's doc-style method type from it, and an annotation attaches to the member as the
          # `%a{rigor:v1:…}` the gem path writes. A line it cannot attach is reported (ADR-32 WD12), never typed.
          class ExtrbsLines
            # Heads the gem reads as something other than a form the tag takes (`@rbs skip`, `@rbs inherits T`, …).
            RESERVED_HEAD = /\A\s*(?:self\b|yields\b|module-self\b|(?:skip|override)\s*\z|(?:inherits|generic|use)\s+[^:\s])/
            # The gem's local-variable token: a parameter name.
            NAME_HEAD = /\A\s*(?<name>[a-z][A-Za-z0-9_]*)/
            # The `%a…` spellings the gem's tokenizer reads at the head of an `@rbs %a` line.
            ANNOTATION_TOKEN = /\A\s*%a(?:\{(?<body>[^}]*)\}|\((?<body>[^)]*)\)|\[(?<body>[^\]]*)\])/
            # A line that continues the item above it: indented past the tag's one space.
            CONTINUATION = /\A#\s{2,}\S/
            BLANK = /\A#\s*\z/
            SKIP = /\A#\s*@rbs\s+skip\s*\z/
            # The reader named in a notice for a line it reads as a continuation.
            READER_NAME = "the built-in inline-RBS reader"

            # `[kind, name]` for an item's text (the first line after the tag, then its continuation lines): `kind` is
            # `:var`, `:return`, `:method`, `:annotation`, or nil when the text is no form the tag takes.
            def self.head(text)
              return [:annotation, nil] if ANNOTATION_TOKEN.match?(text)
              return [:method, nil] if text.match?(/\A\s*\(/)
              return [nil, nil] if RESERVED_HEAD.match?(text)
              return [:return, nil] if text.match?(/\A\s*return\b/)

              name = NAME_HEAD.match(text)
              name ? [:var, name[:name].to_sym] : [nil, nil]
            end

            # @param prism — the file's `Prism::ParseResult`.
            # @param declarations — the parser's top-level declarations, for the names the file declares.
            def initialize(prism, declarations)
              @comments = prism.comments.select { |comment| ExtrbsComments::TAG.match?(comment.location.slice) }
              @opt_in = ExtrbsComments::OptIn.new(prism)
              @program = prism.value
              @declared = ExtrbsComments.declared_names(declarations)
              @declaration_lines = declaration_lines(declarations)
              @read = {}
              @notices = []
            end

            # ADR-93 WD1, as {ExtrbsComments.present?} rules it: a one-space line directly above a `def` that reads as
            # a form the tag takes, and for `name: T` names a parameter of that `def`.
            def present?
              @comments.any? do |comment|
                match = ExtrbsComments::TAG.match(comment.location.slice)
                next false unless match[:space] == " "

                first = comment.location.slice.delete_prefix(ExtrbsComments::NORMATIVE)
                kind, name = self.class.head(first)
                @opt_in.opts_in_as?(comment, kind, first.match?(/:\s*\S/), name: name)
              end
            end

            # The tagged lines in `member`'s comment block, marked read so they draw no stray-line notice.
            def tagged(member)
              comments = member.leading_comment&.comments || []
              tags = comments.select { |comment| ExtrbsComments::TAG.match?(comment.location.slice) }
              tags.each { |comment| @read[comment.location.start_offset] = true }
              tags
            end

            # Reads `member`'s lines. `nesting` — the absolute names of the enclosing declarations; `neighbour_return`
            # — a return the built-in parser leaves unread (an endless `def`'s trailing `#:`) states the slot.
            def apply(member, nesting, neighbour_return:)
              names = ExtrbsComments::NameScope.new(nesting: nesting, declared: @declared, variables: [])
              rewrite = Member.new(member, names, neighbour_return: neighbour_return)
              rewrite.apply(member.leading_comment.comments)
              @notices.concat(rewrite.notices)
              rewrite
            end

            # The notices for every line read, then for every tagged line no `def` read.
            def notices
              @notices + @comments.reject { |comment| @read[comment.location.start_offset] }.map do |comment|
                stray_notice(comment)
              end
            end

            private

            def stray_notice(comment)
              definition = @opt_in.definition_after(comment)
              if definition && @opt_in.block_texts(comment).any?(SKIP)
                ExtrbsComments.notice(comment, ExtrbsComments::Unattached::SKIP_REASON)
              elsif definition && top_level?(definition)
                ExtrbsComments.notice(comment, ExtrbsComments::Unattached::TOP_LEVEL_REASON)
              elsif @declaration_lines.include?(@opt_in.line_after_block(comment))
                ExtrbsComments.not_on_a_method_notice(comment)
              else
                ExtrbsComments.notice(comment, ExtrbsComments::Unattached::STRAY_REASON)
              end
            end

            def top_level?(definition)
              statements = @program.respond_to?(:statements) && @program.statements ? @program.statements.body : []
              statements.any? { |node| node.equal?(definition) }
            end

            # The lines a declaration or a member other than a `def` starts on.
            def declaration_lines(nodes, lines = Set.new)
              nodes.each do |node|
                next if node.is_a?(::RBS::AST::Ruby::Members::DefMember)

                lines << node.node.location.start_line if node.respond_to?(:node)
                declaration_lines(node.members, lines) if node.respond_to?(:members)
              end
              lines
            end

            # One `def`'s lines, under {ExtrbsComments::SlotRules}' rulings.
            class Member
              include ExtrbsComments::SlotRules

              attr_reader :notices, :annotations

              def initialize(member, names, neighbour_return:)
                @member = member
                @names = names
                @neighbour_return = neighbour_return
                @doc = member.method_type.type_annotations
                @notices = []
                @annotations = []
                @params = []
                @return = nil
              end

              def apply(comments)
                items = []
                comments.each_with_index do |comment, index|
                  match = ExtrbsComments::TAG.match(comment.location.slice)
                  next if match.nil?

                  if match[:space] == " "
                    items.concat(read_item(comment, continuation(comments.drop(index + 1))))
                  else
                    absorbed_by = absorbed?(comments, index) ? READER_NAME : nil
                    @notices << ExtrbsComments.misplaced_notice(comment, absorbed_by: absorbed_by)
                  end
                end
                apply_items(items)
                self
              end

              # The member's method type with the slots this declared, or nil when it declared none.
              def method_type
                return nil if @params.empty? && @return.nil?

                existing = @doc.is_a?(ruby_ast::Members::MethodTypeAnnotation::DocStyle) ? @doc : nil
                params = (existing&.all_param_annotations || []).grep(ruby_ast::Annotations::Base) + @params
                doc, = ruby_ast::Members::MethodTypeAnnotation::DocStyle.build(
                  params, @return || existing&.return_type_annotation, @member.node
                )
                ruby_ast::Members::MethodTypeAnnotation.new(type_annotations: doc)
              end

              private

              def ruby_ast
                ::RBS::AST::Ruby
              end

              # The lines after a tag that continue it: indented past the tag, blank lines between them included.
              def continuation(rest)
                lines = rest.take_while { |comment| comment.location.slice.match?(Regexp.union(CONTINUATION, BLANK)) }
                lines.pop while lines.any? && lines.last.location.slice.match?(BLANK)
                lines
              end

              def read_item(comment, lines)
                first = comment.location.slice.delete_prefix(ExtrbsComments::NORMATIVE)
                text = [first, *lines.map { |line| line.location.slice.delete_prefix("#") }].join("\n")
                kind, name = ExtrbsLines.head(text)
                case kind
                when :var then slot_item(name, text, comment, ExtrbsComments::NO_PARAMETER_TYPE)
                when :return then slot_item(:return, text, comment, ExtrbsComments::NO_RETURN_TYPE)
                when :method then method_items(text, comment)
                when :annotation then annotation_items(text, comment)
                else unread(comment, ExtrbsComments::NOT_A_FORM)
                end
              end

              def slot_item(key, text, comment, empty_reason)
                head = /\A\s*#{Regexp.escape(key.to_s)}\s*:/
                payload = head.match?(text) ? ExtrbsComments::Payload.normalize(text.sub(head, "")) : nil
                return unread(comment, empty_reason) if payload.nil? || payload.empty?

                [ExtrbsComments::Item.new(key: key, payload: payload, comment: comment)]
              end

              # The leading `%a…` tokens attach as they are; a method type after them is read as the method form.
              def annotation_items(text, comment)
                rest = text
                while (token = ANNOTATION_TOKEN.match(rest))
                  @annotations << token[:body]
                  rest = token.post_match
                end
                rest.strip.empty? ? [] : method_items(rest, comment, annotated: true)
              end

              # A tagged line after an `@rbs` / `#:` line, indented past its tag, continues that annotation for the
              # built-in parser, as it does for the gem.
              def absorbed?(comments, index)
                return false unless comments[index].location.slice.match?(/\A#\s{2,}/)

                comments.take(index).reduce(false) do |in_annotation, comment|
                  slice = comment.location.slice
                  text = slice.start_with?("# ") ? slice.delete_prefix("# ") : slice.delete_prefix("#")
                  if slice.start_with?("#:") || text.match?(/\A@rbs\b/) then true
                  elsif text.match?(/\A\S/) then false
                  else in_annotation
                  end
                end
              end

              def annotate(item)
                spelling = annotation_spelling(item)
                return nil if spelling.nil?

                @annotations << spelling.delete_prefix("%a")[1...-1]
              end

              # Declares the slot as `@rbs key: type_text` would, read by the built-in parser's annotation grammar.
              def declare(item, type_text)
                source = "@rbs #{item.key}: #{type_text}"
                annotation = ::RBS::Parser.parse_inline_leading_annotation(source, 0...source.length)
                case annotation
                when ruby_ast::Annotations::ReturnTypeAnnotation then @return = annotation
                when ruby_ast::Annotations::ParamTypeAnnotation then @params << annotation
                end
              rescue ::RBS::ParsingError
                nil
              end

              def declared?(key)
                return true if @doc.is_a?(Array)
                return true if key == :return && (@neighbour_return || @return || doc_return)

                @params.any? { |param| param_name(param) == key } ||
                  doc_params.any? { |param| param.is_a?(ruby_ast::Annotations::ParamTypeAnnotation) && param_name(param) == key }
              end

              # The trailing `#:` of an endless `def` states the return, but the built-in parser does not read it, so
              # nothing binds: neither line declares the return.
              def beside_neighbour_reason(key)
                return super unless key == :return && @neighbour_return && !doc_return && @return.nil?

                "is plain RBS beside a trailing `#:` on an endless `def` that states it, which the built-in inline-RBS " \
                  "reader does not read either, so the return is not declared"
              end

              def doc_return
                @doc.respond_to?(:return_type_annotation) && @doc.return_type_annotation
              end

              def doc_params
                @doc.respond_to?(:all_param_annotations) ? @doc.all_param_annotations : []
              end

              def param_name(annotation)
                annotation.name_location.source.to_sym
              end
            end
          end
        end
      end
    end
  end
end
