# frozen_string_literal: true

module Rigor
  module Plugin
    class RbsInline < Base
      module ExtrbsComments
        # One `@extrbs` item: a slot (`:return` or a parameter name), its payload text, and the comment line it came
        # from.
        Item = Data.define(:key, :payload, :comment)

        # The rulings for an `@extrbs` line's items, shared by both readers so they rule alike: how a method type
        # splits into slots, which slots a `def` has, and what a slot does with its payload ({Payload}). A reader
        # supplies the three hooks that touch its own annotation model:
        #
        # - `annotate(item)` — attach the `%a{rigor:v1:…}` annotation {#annotation_spelling} spells; truthy when it did;
        # - `declare(item, type_text)` — declare the slot as `@rbs key: type_text` would; truthy when it did;
        # - `declared?(key)` — whether an `@rbs` / `#:` line already states the slot.
        #
        # It reads `@member.node` (the `Prism::DefNode`), `@names` ({NameScope}) and appends to `@notices`.
        module SlotRules
          # The `%a…` delimiters both readers accept, in the order the RBS writer tries them.
          DELIMITERS = [%w[{ }].freeze, %w[( )].freeze, %w[[ ]].freeze].freeze

          private

          def apply_items(items)
            unique(items).each { |item| apply_slot(item) }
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
            return slot_notice(item, beside_neighbour_reason(item.key)) if declared?(item.key)

            declare(item, classified.erasure.to_s) || unrepresentable(item)
          end

          # Why a plain slot beside a neighbour was not read. A reader whose neighbour it could not read says so.
          def beside_neighbour_reason(_key)
            "is plain RBS beside an `@rbs` / `#:` line that states it; the neighbour binds (the consistency check is " \
              "#1075)"
          end

          def apply_refined(item, classified)
            annotate(item) || unrepresentable(item)
            return if declared?(item.key) || classified.erasure.nil?

            declare(item, classified.erasure.to_s)
          end

          # The `%a{rigor:v1:…}` spelling that says what the slot says, in a delimiter the payload does not close, or
          # `nil` when every delimiter is closed by it.
          def annotation_spelling(item)
            directive = if item.key == :return
                          "rigor:v1:return: #{item.payload}"
                        else
                          "rigor:v1:param: #{item.key} is #{item.payload}"
                        end
            open, close = DELIMITERS.find { |_, closer| !directive.include?(closer) }
            open && "%a#{open}#{directive}#{close}"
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
