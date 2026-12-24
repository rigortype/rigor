# frozen_string_literal: true

require_relative "../type"

module Rigor
  module Inference
    # Issue #4218 — a union with an untyped arm beside typed ones (`:add | :sub | Dynamic[top]`).
    module UntypedArm
      # The name of the mark on a scope only an untyped arm reaches. No Ruby local is spelled so.
      PATH = :"untyped path"
      BOOLEAN_CLASSES = %w[TrueClass FalseClass].freeze
      private_constant :PATH, :BOOLEAN_CLASSES

      module_function

      # Whether `type` names classes and nothing narrower: it lists no value (`:add | :sub`) and refines no class.
      def classes_only?(type)
        case type
        when Type::Nominal then !BOOLEAN_CLASSES.include?(type.class_name) && type.type_args.all? { classes_only?(it) }
        when Type::Union then type.members.all? { classes_only?(it) }
        when Type::Tuple then type.elements.all? { classes_only?(it) }
        when Type::Constant then type.value.nil?
        else type.is_a?(Type::Dynamic)
        end
      end

      # `type` without its untyped arms, or nil when it has none beside a part that lists values.
      def typed_part(type)
        return nil unless type.is_a?(Type::Union)

        typed = type.members.reject { |member| Type::Combinator.untyped?(member) }
        return nil if typed.size == type.members.size || typed.all? { |member| classes_only?(member) }

        Type::Combinator.union(*typed)
      end

      # The join of `types`, of which one is untyped: the ones that list values beside an untyped arm, else untyped.
      def join(types)
        listed = types.compact.reject { |type| Type::Combinator.untyped?(type) || classes_only?(type) }
        Type::Combinator.union(*listed, Type::Combinator.untyped)
      end

      # The block parameter types of a call on `receiver`, which are none where it has an untyped arm: the block answers
      # those of a receiver.
      def block_params(receiver)
        types = yield(receiver)
        return types unless types.empty? && (typed = typed_part(receiver))

        yield(typed).map { |type| join([type, Type::Combinator.untyped]) }
      end

      # Whether only an untyped arm of a variable is left on `path`, an edge out of `entry`: `entry` types the variable
      # `:add | :sub | Dynamic[top]` and `path` types it `Dynamic[top]`.
      def only_path?(entry, path)
        left_untyped?(entry.locals, path.locals) || left_untyped?(entry.ivars, path.ivars)
      end

      def left_untyped?(entry_types, path_types)
        return false if entry_types.equal?(path_types)

        entry_types.any? do |name, type|
          left = path_types[name]
          !left.equal?(type) && left && Type::Combinator.untyped?(left) && typed_part(type)
        end
      end

      # `path`, an edge out of `entry`, marked when only an untyped arm reaches it.
      def enter(entry, path)
        only_path?(entry, path) ? path.with_popped_element_mark(PATH) : path
      end

      # `result`, the `[type, scope]` of a path {.enter} marked, beside the scopes of the `live` paths: its own `nil`
      # and the `nil` of a local a live path binds are untyped.
      def leave((type, scope), live)
        names = live.flat_map { |other| other.locals.keys }.uniq
        scope = names.reduce(scope.without_local_declaration_marks(PATH)) do |path, name|
          own = path.local(name)
          next path unless own.nil? || (nil_bearing?(own) && live.all? { |other| nil_free_local?(other, name) })

          path.with_local(name, Type::Combinator.untyped)
        end
        [without_nil(type), scope]
      end

      # `type`, the value a `return` or `next` in `scope` carries, without the `nil` of a path only an untyped arm
      # reaches.
      def carried(type, scope)
        scope.declaration_sourced?(:popped_element, PATH) ? without_nil(type) : type
      end

      def nil_free_local?(scope, name)
        type = scope.local(name)
        type.nil? || !nil_bearing?(type)
      end

      # `type` with an untyped arm in place of its `nil`.
      def without_nil(type)
        members = type.is_a?(Type::Union) ? type.members : [type]
        return type unless members.any? { |member| member.is_a?(Type::Constant) && member.value.nil? }

        kept = members.reject { |member| member.is_a?(Type::Constant) && member.value.nil? }
        Type::Combinator.union(*kept, Type::Combinator.untyped)
      end

      # Whether `type` holds a `nil`, an element of a tuple or a type argument included.
      def nil_bearing?(type)
        case type
        when Type::Union then type.members.any? { |member| nil_bearing?(member) }
        when Type::Constant then type.value.nil?
        when Type::Nominal then type.class_name == "NilClass" || type.type_args.any? { |arg| nil_bearing?(arg) }
        when Type::Tuple then type.elements.any? { |element| nil_bearing?(element) }
        else false
        end
      end

      # What a call on a receiver that lists values beside an untyped arm answers, where the listed part alone answers
      # listed values again (`op.to_sym`): these beside an untyped arm, in place of an untyped answer.
      def credit_receiver(answer, receiver)
        return answer unless answer.nil? || Type::Combinator.untyped?(answer)

        typed = typed_part(receiver)
        return answer unless typed

        listed = yield(typed)
        return answer if listed.nil? || classes_only?(listed) || nil_bearing?(listed)

        Type::Combinator.union(listed, Type::Combinator.untyped)
      end

      # What a call answers over an argument with an untyped arm: the block types the call over the typed arms alone.
      # Where these rule out the `nil` of `answer`, or answer listed values in place of a class (`1 - bit`), that is the
      # answer, beside an untyped arm.
      def credit(answer, args)
        nil_bearing = nil_bearing?(answer)
        return answer unless (nil_bearing || classes_only?(answer)) && args.any? { |arg| typed_part(arg) }

        typed = yield(args.map { |arg| typed_part(arg) || arg })
        return answer if typed.nil? || typed.is_a?(Type::Bot) || nil_bearing?(typed)
        return answer if classes_only?(typed) && !nil_bearing

        Type::Combinator.union(typed, Type::Combinator.untyped)
      end
    end
  end
end
