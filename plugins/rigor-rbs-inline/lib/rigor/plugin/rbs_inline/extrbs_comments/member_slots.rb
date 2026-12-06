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
            return slot_notice(item, "names no parameter of this method") unless slot_exists?(item.key)

            classified = Payload.classify(item.payload)
            case classified.kind
            when :plain then apply_plain(item, classified)
            when :refined then apply_refined(item, classified)
            else annotate(item) || unrepresentable(item)
            end
          end

          # Beside an `@rbs` / `#:` for the same slot, a type the refinement grammar also reads attaches as the
          # annotation, so the neighbour still binds and RBS::Extended's exceeds check compares the two. One it does
          # not read (`:asc | :desc`) replaces the neighbour's type for the slot.
          def apply_plain(item, classified)
            readable = !Payload.refinement(item.payload).nil?
            return if readable && declared?(item.key) && annotate(item)
            return if declare(item, classified.erasure.to_s, replace: true)
            return if readable && annotate(item)

            slot_notice(item, "could not be merged into the method type the `#:` / `@rbs` line beside it states; " \
                              "write the type there")
          end

          def apply_refined(item, classified)
            annotate(item) || unrepresentable(item)
            return if declared?(item.key) || classified.erasure.nil?

            declare(item, classified.erasure.to_s, replace: false)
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

          # Declares the slot as `@rbs key: type` would. With `replace:`, an existing declaration of the slot is
          # replaced: a `ReturnType` / `VarType` by the new line, a method type by the same method type with the
          # slot's type substituted.
          def declare(item, type_text, replace:)
            return splice(item.key, type_text) if method_typed?
            return false if item.key == :return && @member.assertion

            annotation = ExtrbsComments.reparse(item.comment.location, ["# @rbs #{item.key}: #{type_text}"])
            return false unless annotation.respond_to?(:type) && annotation.type

            @parsing_result.annotations.reject! { |existing| declares?(existing, item.key) } if replace
            @parsing_result.annotations << annotation
            true
          end

          # The method types with the slot's type substituted, put in place of the originals; `nil` when one
          # cannot be.
          def splice(key, type_text)
            type = Payload.rbs_type(type_text)
            return nil if type.nil?

            originals = @parsing_result.each_annotation.select { |a| method_type_annotation?(a) }
            return nil unless originals.all?(::RBS::Inline::AST::Annotations::MethodTypeAssertion)

            replacements = originals.map { |original| respliced(original, key, type) }
            return nil if replacements.any?(&:nil?)

            originals.zip(replacements).each do |original, replacement|
              index = @parsing_result.annotations.index { |a| a.equal?(original) }
              @parsing_result.annotations[index] = replacement
            end
            replacements
          end

          def respliced(original, key, type)
            method_type = original.method_type
            function = method_type.type
            return nil unless function.is_a?(::RBS::Types::Function)

            updated = key == :return ? function.with_return_type(type) : with_param_type(function, key, type)
            return nil if updated.nil?

            location = original.source.comments.first.location
            replacement = ExtrbsComments.reparse(location, ["#: #{method_type.update(type: updated)}"])
            replacement.is_a?(::RBS::Inline::AST::Annotations::MethodTypeAssertion) ? replacement : nil
          end

          def with_param_type(function, name, type)
            %i[required_keywords optional_keywords].each do |field|
              params = function.public_send(field)
              next unless params.key?(name)

              return function.update(field => params.merge(name => params[name].map_type { type }))
            end
            positional = function.required_positionals + function.optional_positionals
            index = positional.index { |param| param.name == name }
            index ||= def_positional_names.index(name) if positional.size == def_positional_names.size
            return nil if index.nil?

            field = index < function.required_positionals.size ? :required_positionals : :optional_positionals
            offset = field == :required_positionals ? index : index - function.required_positionals.size
            params = function.public_send(field).dup
            params[offset] = params[offset].map_type { type }
            function.update(field => params)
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
