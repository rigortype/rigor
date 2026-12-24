# frozen_string_literal: true

require "prism"

require_relative "../type"
require_relative "dynamic_origin"

module Rigor
  module Inference
    # Issue #4218 — what a union of listed values and an untyped arm (`:add | :sub | Dynamic[top]`) still proves.
    # {ElementStoreFloor} answers one for an element whose class stores something the listed values do not cover.
    #
    # The untyped arm withholds every report about the value itself, an argument or return type mismatch included. The
    # listed values keep proving what they proved: `LABELS[op]` finds a key for each of them, and a `case` over them is
    # exhaustive. So a `nil` that only the untyped arm can reach is untyped, not `nil`: Rigor cannot tell whether a
    # value reaches it, and `label = LABELS[op]; label.upcase` would report on correct code. Three places apply that:
    #
    # - a call over such an argument or receiver ({.credit}, {.credit_receiver});
    # - a path past a test only the untyped arm fails ({.enter}, {.leave}, {.carried});
    # - a value taken out of such a union, by destructuring or a block parameter ({.taken}, {.block_params}).
    #
    # A union whose typed part names only classes (`String | Dynamic[top]`) proves nothing of the sort, and is left to
    # the rules that read it before. So is one that holds a part of a class (`non-negative-int | Dynamic[top]`): a test
    # splits it into values the binding did not list, which a merge cannot tell from the untyped arm's. Normative
    # statement: `docs/internal-spec/inference-engine.md` § "Listed values beside an untyped arm".
    module UntypedArm
      # The name of the mark on a scope only an untyped arm reaches. No Ruby local is spelled so.
      PATH = :"untyped path"
      # The same for a `return` in a block inside such a path.
      RETURN_PATH = :"untyped path, return"
      BOOLEAN_CLASSES = %w[TrueClass FalseClass].freeze
      private_constant :PATH, :RETURN_PATH, :BOOLEAN_CLASSES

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

      # Whether `type` holds a part of a class that is no plain value (`non-negative-int`, `non-empty-string`).
      def refined?(type)
        case type
        when Type::Union then type.members.any? { refined?(it) }
        when Type::Tuple then type.elements.any? { refined?(it) }
        when Type::HashShape then type.pairs.values.any? { refined?(it) }
        when Type::Nominal then type.type_args.any? { refined?(it) }
        else !(type.is_a?(Type::Constant) || type.is_a?(Type::Dynamic) || type.is_a?(Type::Singleton))
        end
      end

      # `type` without its untyped arms, or nil when it has none beside a part that lists plain values.
      def typed_part(type)
        return nil unless type.is_a?(Type::Union)

        typed = type.members.reject { |member| Type::Combinator.untyped?(member) }
        return nil if typed.size == type.members.size || typed.all? { classes_only?(it) } || typed.any? { refined?(it) }

        Type::Combinator.union(*typed)
      end

      # Whether a value of type `type` proves no mismatch where `expected` is asked for. The listed values of
      # `:a | Dynamic[top]` are not all it may be, so one of them `expected` refuses is no proof (`list = [0];
      # list << x; take_string(list.last)`). A `nil` among them that `expected` refuses is.
      def withholds_mismatch?(type, expected)
        return false if typed_part(type).nil?

        type.members.none? { |member| nil_value?(member) && expected.accepts(member).no? }
      end

      # The join of `types`, one of them untyped: the ones that list values beside an untyped arm, else untyped.
      def join(types)
        beside(Type::Combinator.union(*types.compact.reject { |type| classes_only?(type) }))
      end

      # `type`, what is taken out of the typed part of a union, as {.join} reads it without its `nil`: the collection
      # may have lost that `nil` in place (`list.compact!`), and the untyped arm covers it. A tuple that holds one goes.
      def taken(type) = join(members_of(type).reject { |member| nil_bearing?(member) })

      # The block parameter types of a call on `receiver`, which nothing answers where it has an untyped arm: those of
      # its typed part, each as {.taken} reads it. The block answers the types for a receiver.
      def block_params(receiver)
        types = yield(receiver)
        return types unless types.empty? && (typed = typed_part(receiver))

        yield(typed).map { |type| taken(type) }
      end

      # What a call on `receiver` answers, `answer` being untyped: the listed values its typed part answers alone
      # (`op.to_sym`, `bit ^ 1`) beside an untyped arm. The block types the call on that part.
      def credit_receiver(answer, receiver)
        return answer unless answer.nil? || Type::Combinator.untyped?(answer)

        typed = typed_part(receiver)
        return answer if typed.nil? || stored_into?(typed)

        listed = yield(typed)
        listed.nil? || classes_only?(listed) || nil_bearing?(listed) ? answer : beside(listed)
      end

      # Whether `type` holds a collection something Rigor cannot place was stored into (`Array[0 | Dynamic[top]]`, what
      # `list = x || [0]; list << "s"` leaves): what it lists is what it held before, not what it answers now.
      def stored_into?(type)
        members_of(type).any? do |member|
          member.is_a?(Type::Nominal) && member.type_args.any? { |arg| members_of(arg).any?(Type::Dynamic) }
        end
      end

      # `joined`, the binding a loop or a fold gives a variable after a pass, `previous` being the one before: a value
      # the pass adds beside an untyped arm, of a class it already lists values of, goes. `count + 1` over
      # `0 | Dynamic[top]` would add one a pass until the whole binding widens, and the untyped arm covers it.
      def settle(previous, joined)
        return joined unless joined.is_a?(Type::Union) && joined.members.any? { |m| Type::Combinator.untyped?(m) }

        known = members_of(previous).grep(Type::Constant)
        Type::Combinator.union(*joined.members.reject { |member| climbs?(member, known) })
      end

      def climbs?(member, known)
        member.is_a?(Type::Constant) && !known.include?(member) &&
          known.any? { |constant| constant.value.instance_of?(member.value.class) }
      end

      def members_of(type) = type.is_a?(Type::Union) ? type.members : [type]

      # What a call answers over an argument with an untyped arm: the block types the call over the typed arms alone.
      # Where these rule out the `nil` of `answer`, or answer listed values in place of a class (`1 - bit`), that is the
      # answer, beside an untyped arm.
      def credit(answer, args)
        nil_bearing = nil_bearing?(answer)
        return answer unless (nil_bearing || classes_only?(answer)) && args.any? { |arg| typed_part(arg) }

        typed_args = args.map { |arg| typed_part(arg) || arg }
        typed = yield(typed_args)
        return answer if typed.nil? || typed.is_a?(Type::Bot) || nil_bearing?(typed)

        nil_bearing || !classes_only?(typed) ? beside(typed) : answer
      end

      # Whether only an untyped arm of a variable is left on `path`, an edge out of `entry`: `entry` types the variable
      # `:add | :sub | Dynamic[top]` and `path` types it `Dynamic[top]`. A variable whose listed values are all truthy
      # and which `predicate` tests for truth alone (`return nil unless op`) does not count: that test expects a `nil`,
      # which an untyped value may well be.
      def only_path?(entry, path, predicate = nil)
        left = left_untyped(entry.locals, path.locals) + left_untyped(entry.ivars, path.ivars)
        return false if left.empty?

        tested = truth_tested(predicate)
        left.any? { |name, typed| !tested.include?(name) || falsey_member?(typed) }
      end

      def falsey_member?(type)
        members_of(type).any? { |member| member.is_a?(Type::Constant) && !member.value }
      end

      NO_NAMES = [].freeze
      private_constant :NO_NAMES

      def left_untyped(entry_types, path_types)
        return NO_NAMES if entry_types.equal?(path_types)

        entry_types.filter_map do |name, type|
          left = path_types[name]
          next if left.equal?(type) || !Type::Combinator.untyped?(left)

          typed = typed_part(type)
          [name, typed] if typed
        end
      end

      # The variables `node`, a predicate, tests for truth alone.
      def truth_tested(node)
        case node
        when Prism::LocalVariableReadNode, Prism::InstanceVariableReadNode then [node.name]
        when Prism::AndNode, Prism::OrNode then truth_tested(node.left) + truth_tested(node.right)
        when Prism::ParenthesesNode
          inner = Narrowing.unwrap_case_subject(node)
          inner.equal?(node) ? NO_NAMES : truth_tested(inner)
        when Prism::CallNode then node.name == :! ? truth_tested(node.receiver) : NO_NAMES
        else NO_NAMES
        end
      end

      # `path`, a scope only an untyped arm reaches ({.only_path?}), with the mark that says so. Inside another such
      # path it has the mark already.
      def enter(path) = path.with_popped_element_mark(PATH)

      # `result`, the `[type, scope]` of a path that ran from {.enter}, which entered as `path`, beside the scopes of
      # the `live` paths: its own `nil`, the `nil` it binds, and a `nil` a live path replaces are untyped.
      # The mark ends where the path joins another.
      def leave((type, scope), path, live)
        names = live.flat_map { |other| other.locals.keys }.uniq
        scope = names.reduce(scope) do |left, name|
          own = left.local(name)
          next left unless own.nil? || (withheld?(own, path.local(name)) && live.all? { |o| nil_free_local?(o, name) })

          left.with_local(name, own.is_a?(Type::Union) ? without_nil(own) : untyped)
        end
        [without_nil(type), scope]
      end

      # Whether the `nil` of `own`, a local at the end of a path, is one the path gives it or the `nil` alone it
      # `entered` with (`v = nil` before the conditional). A `"text" | nil` it entered with holds a `nil` of its own.
      def withheld?(own, entered)
        nil_bearing?(own) && (own != entered || (own.is_a?(Type::Constant) && own.value.nil?))
      end

      def marked?(scope, mark = PATH) = scope.declaration_sourced?(:popped_element, mark)

      # `scope`, the entry of a block's body, where a `next` or `break` answers for the block and not for the path
      # around it. A `return` still leaves that path.
      def enter_block(scope)
        return scope unless marked?(scope)

        scope.without_local_declaration_marks(PATH).with_popped_element_mark(RETURN_PATH)
      end

      # `type`, the value of `path`, an edge out of `entry`, without the `nil` where only an untyped arm reaches it.
      def missed(type, entry, path) = only_path?(entry, path) ? without_nil(type) : type

      # `type`, the value the jump `node` in `scope` carries, without the `nil` of a path only an untyped arm reaches.
      def carried(type, node, scope)
        marked?(scope) || (node.is_a?(Prism::ReturnNode) && marked?(scope, RETURN_PATH)) ? without_nil(type) : type
      end

      def nil_free_local?(scope, name)
        type = scope.local(name)
        type.nil? || !nil_bearing?(type)
      end

      # `type` with an untyped arm in place of its `nil`.
      def without_nil(type)
        members = members_of(type)
        kept = members.reject { |member| member.is_a?(Type::Constant) && member.value.nil? }
        kept.size == members.size ? type : beside(Type::Combinator.union(*kept))
      end

      # Whether `type` holds a `nil`, an element of a tuple included.
      def nil_bearing?(type)
        case type
        when Type::Union then type.members.any? { |member| nil_bearing?(member) }
        when Type::Tuple then type.elements.any? { |element| nil_bearing?(element) }
        else nil_value?(type)
        end
      end

      def nil_value?(type)
        case type
        when Type::Constant then type.value.nil?
        when Type::Nominal then type.class_name == "NilClass"
        else false
        end
      end

      private_class_method :untyped, :stored_into?, :climbs?, :left_untyped,
                           :truth_tested, :falsey_member?, :withheld?, :marked?, :nil_free_local?, :nil_bearing?,
                           :nil_value?, :members_of
    end
  end
end
