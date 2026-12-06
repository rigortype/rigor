# frozen_string_literal: true

module Rigor
  module Plugin
    class RbsInline < Base
      module ExtrbsComments
        # The slot half of {MemberRewrite}: how one `[key, payload]` lands in the gem's annotation list. Every
        # annotation added here is built by re-reading the `@rbs` comment that would state it, on the `@extrbs`
        # line's own line and column, so it is indistinguishable from one the gem built.
        module MemberSlots
          # The `%a…` delimiters the gem's tokenizer accepts, in the order the RBS writer tries them.
          DELIMITERS = [%w[{ }].freeze, %w[( )].freeze, %w[[ ]].freeze].freeze
          # The gem's method-type annotations, by name: this file loads before (and without) `rbs/inline`.
          METHOD_TYPE_ANNOTATIONS = %i[MethodTypeAssertion Method Dot3Assertion].freeze

          private

          def apply_slot(item)
            unless slot_exists?(item.key)
              return slot_notice(item, "names no parameter of this method") unless other_parameter?(item.key)

              return slot_notice(item, "names a parameter `@extrbs` does not type (a post-required, `*rest`, " \
                                       "`**rest` or block parameter)")
            end

            classified = Payload.classify(item.payload, @names)
            case classified.kind
            when :plain then apply_plain(item, classified)
            when :refined then apply_refined(item, classified)
            else apply_unknown(item, classified)
            end
          end

          # A payload only the engine can resolve attaches as the annotation, unless it names a class by a relative
          # name: the annotation would resolve it from the top level, not where the member is declared (#3795).
          def apply_unknown(item, classified)
            if classified.rbs && @names.relative_class?(classified.rbs)
              return slot_notice(item, "names a class by a relative name in a type Rigor can only attach as an " \
                                       "annotation, which would resolve it from the top level (#3795); write it " \
                                       "fully qualified (`::A::B`)")
            end

            annotate(item) || unrepresentable(item)
          end

          # A plain type is declared as the `@rbs` line it spells, so RBS resolves its names. Beside an `@rbs` / `#:`
          # that states the same slot it is not read, by either route: the neighbour binds. Until ADR-112 WD5's
          # consistency check (#1075) compares the two, Rigor cannot tell which is right, and attaching it as the
          # annotation would resolve its names from the top level (#3795).
          def apply_plain(item, classified)
            if declared?(item.key)
              return slot_notice(item, "is plain RBS beside an `@rbs` / `#:` line that states it; the neighbour " \
                                       "binds (the consistency check is #1075)")
            end

            declare(item, classified.erasure.to_s) || unrepresentable(item)
          end

          def apply_refined(item, classified)
            annotate(item) || unrepresentable(item)
            return if declared?(item.key) || classified.erasure.nil?

            declare(item, classified.erasure.to_s)
          end

          # The `%a{rigor:v1:…}` annotation that says what the slot says, appended to the member. Returns it, or
          # `nil` when it cannot be spelled.
          def annotate(item)
            directive = if item.key == :return
                          "rigor:v1:return: #{item.payload}"
                        else
                          "rigor:v1:param: #{item.key} is #{item.payload}"
                        end
            open, close = DELIMITERS.find { |_, closer| !directive.include?(closer) }
            return nil if open.nil?

            annotation = ExtrbsComments.reparse(item.comment.location, ["# @rbs %a#{open}#{directive}#{close}"])
            return nil unless annotation.is_a?(::RBS::Inline::AST::Annotations::RBSAnnotation)

            @parsing_result.annotations << annotation
            annotation
          end

          # Declares a slot nothing else states, as `@rbs key: type` would. Returns the annotation, or `nil`.
          def declare(item, type_text)
            annotation = ExtrbsComments.reparse(item.comment.location, ["# @rbs #{item.key}: #{type_text}"])
            return nil unless annotation.respond_to?(:type) && annotation.type

            @parsing_result.annotations << annotation
            annotation
          end

          def declared?(key)
            return true if method_typed?
            return true if key == :return && @member.assertion

            @parsing_result.each_annotation.any? { |annotation| declares?(annotation, key) && annotation.type }
          end

          def declares?(annotation, key)
            case annotation
            when ::RBS::Inline::AST::Annotations::ReturnType then key == :return
            when ::RBS::Inline::AST::Annotations::VarType then annotation.name == key
            else false
            end
          end

          def method_typed?
            @parsing_result.each_annotation.any? { |annotation| method_type_annotation?(annotation) }
          end

          def method_type_annotation?(annotation)
            METHOD_TYPE_ANNOTATIONS.any? { |name| annotation.is_a?(::RBS::Inline::AST::Annotations.const_get(name)) }
          end

          def slot_exists?(key)
            key == :return || def_positional_names.include?(key) || def_keyword_names.include?(key)
          end

          # A parameter of the `def` that is not a slot `@extrbs` types: post-required (rbs-inline declares none,
          # #3796), `*rest`, `**rest` or `&block`.
          def other_parameter?(key)
            parameters = @member.node.parameters
            return false if parameters.nil?

            others = parameters.posts + [parameters.rest, parameters.keyword_rest, parameters.block]
            others.compact.any? { |param| param.respond_to?(:name) && param.name == key }
          end

          def def_positional_names
            parameters = @member.node.parameters
            return [] if parameters.nil?

            (parameters.requireds + parameters.optionals).map { |param| param.respond_to?(:name) ? param.name : nil }
          end

          def def_keyword_names
            parameters = @member.node.parameters
            parameters.nil? ? [] : parameters.keywords.map(&:name)
          end

          def slot_label(key)
            key == :return ? "return" : key.to_s
          end

          def unrepresentable(item)
            slot_notice(item, "holds a type that cannot be carried as an `%a{rigor:v1:…}` annotation")
          end

          def slot_notice(item, reason)
            @notices << ExtrbsComments.notice(item.comment, "`#{slot_label(item.key)}` #{reason}, so it was not applied")
          end
        end
      end
    end
  end
end
