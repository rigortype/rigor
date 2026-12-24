# frozen_string_literal: true

require_relative "../type"
require_relative "dynamic_origin"

module Rigor
  module Inference
    # Issue #4218 — what a union of listed values and an untyped arm (`:add | :sub | Dynamic[top]`) still proves.
    # {ElementStoreFloor} answers one for an element whose class stores something the listed values do not cover.
    #
    # The untyped arm withholds every report about the value itself. The listed values keep proving what they proved:
    # `LABELS[op]` finds a key for each of them, and a `case` over them is exhaustive. So a `nil` that only the untyped
    # arm can reach is untyped, not `nil`: Rigor cannot tell whether a value reaches it, and `label = LABELS[op];
    # label.upcase` would report on correct code. Three places apply that:
    #
    # - a call over such an argument or receiver ({.credit}, {.credit_receiver});
    # - a path past a test only the untyped arm fails ({.enter}, {.leave}, {.carried});
    # - a value taken out of such a union, by destructuring or a block parameter ({.join}, {.block_params}).
    #
    # A union whose typed part names only classes (`String | Dynamic[top]`) proves nothing of the sort, and is left to
    # the rules that read it before. Normative statement: `docs/internal-spec/inference-engine.md` § "Listed values
    # beside an untyped arm".
    module UntypedArm
      # The name of the mark on a scope only an untyped arm reaches. No Ruby local is spelled so.
      PATH = :"untyped path"
      BOOLEAN_CLASSES = %w[TrueClass FalseClass].freeze
      private_constant :PATH, :BOOLEAN_CLASSES

      module_function

      def untyped = DynamicOrigin.untyped(DynamicOrigin::WITHHELD_MUTATION_FLOOR)

      # `type` beside an untyped arm.
      def beside(type) = Type::Combinator.union(type, untyped)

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

      # The join of `types`, one of them untyped: the ones that list values beside an untyped arm, else untyped.
      def join(types)
        beside(Type::Combinator.union(*types.compact.reject { |type| classes_only?(type) }))
      end

      # The block parameter types of a call on `receiver`, which nothing answers where it has an untyped arm: those of
      # its typed part, each as {.join} reads it. The block answers the types for a receiver.
      def block_params(receiver)
        types = yield(receiver)
        return types unless types.empty? && (typed = typed_part(receiver))

        yield(typed).map { |type| join([type]) }
      end

      # What a call on `receiver` answers, `answer` being untyped: the listed values its typed part answers alone
      # (`op.to_sym`, `bit + 1`) beside an untyped arm. The block types the call on that part.
      def credit_receiver(answer, receiver)
        return answer unless answer.nil? || Type::Combinator.untyped?(answer)

        typed = typed_part(receiver)
        listed = typed && yield(typed)
        return answer if listed.nil? || classes_only?(listed) || nil_bearing?(listed)

        beside(listed)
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

        beside(typed)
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
          !left.equal?(type) && Type::Combinator.untyped?(left) && typed_part(type)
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

          path.with_local(name, untyped)
        end
        [without_nil(type), scope]
      end

      # `type`, the value of `path`, an edge out of `entry`, without the `nil` where only an untyped arm reaches it.
      def missed(type, entry, path) = only_path?(entry, path) ? without_nil(type) : type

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
        kept = members.reject { |member| member.is_a?(Type::Constant) && member.value.nil? }
        kept.size == members.size ? type : beside(Type::Combinator.union(*kept))
      end

      # Whether `type` holds a `nil`, an element of a tuple included.
      def nil_bearing?(type)
        case type
        when Type::Union then type.members.any? { |member| nil_bearing?(member) }
        when Type::Constant then type.value.nil?
        when Type::Nominal then type.class_name == "NilClass"
        when Type::Tuple then type.elements.any? { |element| nil_bearing?(element) }
        else false
        end
      end

      private_class_method :left_untyped?, :nil_free_local?, :nil_bearing?, :untyped
    end
  end
end
