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
        #
        # The rulings are {SlotRules}, shared with the built-in reader; this class reads the gem's annotations.
        class MemberRewrite
          include MemberSlots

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
                @notices << ExtrbsComments.misplaced_notice(comment, absorbed_by: absorbed?(comment) ? "rbs-inline" : nil)
              end
            end
            apply_items(items)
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
            else unread(first, NOT_A_FORM)
            end
          end

          def var_item(annotation, comment)
            payload = after(annotation, /\A\s*@rbs\s+#{Regexp.escape(annotation.name.to_s)}\s*:/)
            return unread(comment, NO_PARAMETER_TYPE) if payload.nil? || payload.empty?

            [Item.new(key: annotation.name, payload: payload, comment: comment)]
          end

          def return_item(annotation, comment)
            payload = after(annotation, /\A\s*@rbs\s+return\s*:/)
            return unread(comment, NO_RETURN_TYPE) if payload.nil? || payload.empty?

            [Item.new(key: :return, payload: payload, comment: comment)]
          end

          def annotation_items(annotation, comment)
            @parsing_result.annotations << annotation
            remainder = SameLineAnnotations.dropped_remainder(annotation)
            remainder.nil? || remainder.empty? ? [] : method_items(remainder, comment, annotated: true)
          end

          def body(annotation)
            annotation.source.string.sub(/\A\s*@rbs\s+/, "")
          end

          def after(annotation, head)
            text = annotation.source.string
            return nil unless head.match?(text)

            Payload.normalize(text.sub(head, ""))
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
