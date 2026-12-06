# frozen_string_literal: true

require_relative "member_slots"

module Rigor
  module Plugin
    class RbsInline < Base
      module ExtrbsComments
        # Applies the `@extrbs` lines of one `def`'s comment block to the gem's annotation list for it.
        #
        # Every item becomes a slot (`:return` or a parameter name) holding a payload, or an `%a{…}` list. A slot
        # then attaches by what its payload is ({Payload}):
        #
        # - refined: the `%a{rigor:v1:return: …}` / `%a{rigor:v1:param: name is …}` annotation. When no `@rbs` /
        #   `#:` states the slot, its erasure is declared as an `@rbs` line would declare it (WD2: Rigor derives
        #   the erasure). When one does, it binds, and the annotation narrows it.
        # - plain: declared as the `@rbs` line it spells, when no `@rbs` / `#:` states the slot. Beside one that
        #   does, it is reported and not read: the neighbour binds until ADR-112 WD5's check (#1075) lands.
        # - unknown: the annotation only, for the engine to resolve or report.
        class MemberRewrite
          include MemberSlots

          Item = Data.define(:key, :payload, :comment)

          def initialize(member, names)
            @member = member
            @names = names
            @parsing_result = member.comments
            @notices = []
          end

          # Returns the WD12 notices for the lines it could not read.
          def apply(comments)
            items = []
            comments.each_with_index do |comment, index|
              match = TAG.match(comment.location.slice)
              next if match.nil?

              if match[:space] == " "
                items.concat(read_item(comments.drop(index)))
              else
                @notices << misplaced_notice(comment)
              end
            end
            unique(items).each { |item| apply_slot(item) }
            @notices
          end

          private

          def read_item(comments)
            first = comments.first
            lines = ["# @rbs#{first.location.slice.delete_prefix(NORMATIVE)}", *comments.drop(1).map { |c| c.location.slice }]
            annotation = ExtrbsComments.reparse(first.location, lines)
            case annotation
            when ::RBS::Inline::AST::Annotations::VarType then var_item(annotation, first)
            when ::RBS::Inline::AST::Annotations::ReturnType then return_item(annotation, first)
            when ::RBS::Inline::AST::Annotations::Method then method_items(body(annotation), first)
            when ::RBS::Inline::AST::Annotations::RBSAnnotation then annotation_items(annotation, first)
            else unread(first, "is not one of the forms `@extrbs` takes (`name: T`, `return: T`, `(T) -> U`, `%a{…}`)")
            end
          end

          def var_item(annotation, comment)
            payload = after(annotation, /\A\s*@rbs\s+#{Regexp.escape(annotation.name.to_s)}\s*:/)
            return unread(comment, "names a parameter but gives it no type") if payload.nil? || payload.empty?

            [Item.new(key: annotation.name, payload: payload, comment: comment)]
          end

          def return_item(annotation, comment)
            payload = after(annotation, /\A\s*@rbs\s+return\s*:/)
            return unread(comment, "gives no return type") if payload.nil? || payload.empty?

            [Item.new(key: :return, payload: payload, comment: comment)]
          end

          def annotation_items(annotation, comment)
            @parsing_result.annotations << annotation
            remainder = SameLineAnnotations.dropped_remainder(annotation)
            remainder.nil? || remainder.empty? ? [] : method_items(remainder, comment, annotated: true)
          end

          # `annotated:` — the line's leading `%a{…}` was attached, so a notice must not say nothing was.
          def method_items(text, comment, annotated: false)
            shape = MethodTypeText.split(Payload.normalize(text))
            if shape.nil?
              return unread(comment, "is a method type `@extrbs` does not read exactly (a splat, block, proc type, " \
                                     "overload, `(?)` or `(...)`)", annotated: annotated)
            end

            slots = method_slots(shape)
            return unread(comment, "does not match the method's parameters", annotated: annotated) if slots.nil?

            slots.map { |key, payload| Item.new(key: key, payload: payload, comment: comment) }
          end

          # `[key, payload]` pairs for the shape, matched against the `def`'s own parameters: positionals by
          # position, keywords by name.
          def method_slots(shape)
            # A post-required parameter has no slot (#3796), so a method type over such a `def` cannot bind whole.
            return nil if @member.node.parameters&.posts&.any?

            positional_names = def_positional_names
            return nil unless shape.positionals.size == positional_names.size
            return nil unless shape.keywords.keys.all? { |name| def_keyword_names.include?(name) }

            pairs = positional_names.zip(shape.positionals).reject { |name, _| name.nil? }
            pairs + shape.keywords.to_a + [[:return, shape.return_type]]
          end

          def body(annotation)
            annotation.source.string.sub(/\A\s*@rbs\s+/, "")
          end

          def after(annotation, head)
            text = annotation.source.string
            return nil unless head.match?(text)

            Payload.normalize(text.sub(head, ""))
          end

          # The first item per slot; a later one for the same slot is reported, not silently dropped.
          def unique(items)
            seen = {}
            items.each_with_object([]) do |item, kept|
              if seen.key?(item.key)
                @notices << ExtrbsComments.notice(item.comment, "states `#{slot_label(item.key)}` a second time; " \
                                                                "the first `@extrbs` line for it is used")
              else
                seen[item.key] = true
                kept << item
              end
            end
          end

          def unread(comment, reason, annotated: false)
            outcome = annotated ? "so its method type was not applied (its `%a{…}` was)" : "so nothing on it was applied"
            @notices << ExtrbsComments.notice(comment, "#{reason}, #{outcome}")
            []
          end

          def misplaced_notice(comment)
            absorbed = absorbed?(comment)
            where = absorbed ? "so rbs-inline reads it as a continuation of the annotation above it" : "so it is not read"
            ExtrbsComments.notice(comment, "is not spelled `# @extrbs` with one space after `#`, #{where}, and " \
                                           "nothing on it was applied. Write it as `# @extrbs …`, first in the " \
                                           "comment block")
          end

          def absorbed?(comment)
            @parsing_result.each_annotation.any? do |annotation|
              annotation.source.comments.drop(1).any? { |line| line.location.start_offset == comment.location.start_offset }
            end
          end
        end
      end
    end
  end
end
