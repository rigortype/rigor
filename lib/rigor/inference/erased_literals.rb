# frozen_string_literal: true

require "prism"

require_relative "../source/node_walker"
require_relative "../type"
require_relative "flow_tracer"

module Rigor
  module Inference
    # Issue #4226 — the type a binding would have had, had a block's mutation not erased the literals of its receiver's
    # elements ({DeepErasure.widen_element_aliases}). `ops.each_with_object([]) { |op, acc| acc << op }` leaves `ops` an
    # `Array[Symbol]` where it was an `Array[:add | :sub]`, and then `l = BOTH[op]` in a later block holds a `nil` that
    # no key of `ops` gives.
    #
    # The binding's type stays erased. The other type is kept beside it as a {ReportDoubt} mark under the ref
    # `[:literals, kind, name]`, whose set holds types in place of reasons, and `call.possible-nil-receiver` declines
    # where that type rules `nil` out ({.rules_out_nil?}). No other reader sees such a mark: the erased type is a
    # supertype of the kept one, so what holds of it holds of both. A `nil` the kept type has too (a key the Hash
    # lacks) is still reported.
    #
    # The mark follows the value into block parameters ({.enter_block}) and plain writes ({.after_write}) by typing the
    # same source again with the kept types in place. Any other rebind drops it (`Scope#with_local`, `#with_ivar`), and
    # so does a mutator called on the variable, so a form this does not follow reports as it did without the mark.
    module ErasedLiterals
      KIND = :literals
      BUILDERS = { local: :with_local, ivar: :with_ivar }.freeze
      IMMUTABLE_CLASSES = Set["Integer", "Float", "Symbol", "NilClass", "TrueClass", "FalseClass"].freeze
      private_constant :BUILDERS, :IMMUTABLE_CLASSES

      module_function

      def mark(scope, kind, name, *types)
        BUILDERS.key?(kind) ? scope.with_report_doubt([KIND, kind, name], *types) : scope
      end

      def drop(scope, kind, name) = scope.without_report_doubt([KIND, kind, name])

      def kept(scope, kind, name) = scope.report_doubts[[KIND, kind, name]]

      # Whether every element of the collection `type` is of a class nothing mutates, so that no block can have changed
      # one in place.
      def immutable_elements?(type)
        case type
        when Type::Tuple then type.elements.all? { |element| immutable?(element) }
        when Type::HashShape then type.pairs.each_value.all? { |value| immutable?(value) }
        when Type::Nominal then type.type_args.any? && type.type_args.all? { |argument| immutable?(argument) }
        when Type::Difference then immutable_elements?(type.base)
        when Type::Union then type.members.all? { |member| immutable_elements?(member) }
        else false
        end
      end

      def immutable?(type)
        case type
        when Type::Constant then IMMUTABLE_CLASSES.include?(type.value.class.name)
        when Type::Nominal then IMMUTABLE_CLASSES.include?(type.class_name)
        when Type::IntegerRange then true
        when Type::Union then type.members.all? { |member| immutable?(member) }
        else false
        end
      end

      # Whether the `nil` in the binding `read` (a local variable read) comes from erased literals alone.
      def rules_out_nil?(read, scope)
        types = kept(scope, :local, read.name)
        !types.nil? && types.all? { |type| Narrowing.narrow_non_nil(type) == type }
      end

      # `post`, the scope past the write of `value` to `name`, run from `entry`. The value is typed as a value here, so
      # an answer that differs from what the write bound is not comparable, and marks nothing.
      def after_write(kind, name, value, entry, post)
        return post unless reads_marked?(value, entry)

        bound = post.public_send(kind, name)
        return post unless unobserved { entry.with_isolated_side_tables.type_of(value) } == bound

        type = unobserved { restored(entry, value).type_of(value) }
        type == bound ? post : mark(post, kind, name, type)
      end

      # `body_scope`, the entry of `call_node`'s block, with a mark on each parameter the receiver's or an argument's
      # kept type types apart. The block answers the parameters' bindings where the scope it is given holds.
      def enter_block(call_node, scope, body_scope)
        return body_scope if scope.report_doubts.empty? || call_node.nil?
        return body_scope unless reads_marked?(call_node.receiver, scope) || reads_marked?(call_node.arguments, scope)

        unobserved { yield(restored(scope, call_node)) }.reduce(body_scope) do |acc, (name, type)|
          type == acc.local(name) ? acc : mark(acc, :local, name, type)
        end
      end

      # `after`, in which `name`'s binding is the one of `before` joined with `added`, with the mark joined alike.
      def rejoined(before, after, kind, name, added)
        types = kept(before, kind, name)
        types ? mark(after, kind, name, *types, added) : after
      end

      # The marks `marks`, joined from `left`'s and `right`'s: past the merge a name holds either side's value, so a
      # side without a mark adds the type it binds.
      def joined(marks, left, right)
        return marks unless marks.any? { |ref, _| ref.first == KIND }

        marks.to_h do |ref, types|
          next [ref, types] unless ref.first == KIND

          bound = [left, right].filter_map { |side| side.public_send(*ref.drop(1)) unless kept(side, *ref.drop(1)) }
          [ref, bound.empty? ? types : (types | bound).freeze]
        end
      end

      def unobserved(&)
        sinks = StatementEvaluator.class_eval("CLAUSE_SINKS")
        OptimisticOrigin.unobserved { TypingState.current.without(sinks, &) }
      end

      # `scope` with each marked binding at the type the mark keeps, and side tables of its own: what is typed there
      # must leave no origin on a node the file's analysis reads.
      def restored(scope, node)
        reads = Source::NodeWalker.each(node).filter_map { |n| n.instance_of?(Prism::ItLocalVariableReadNode) ? :it : (n.name if n.respond_to?(:name)) }
        FlowTracer.suspended do
          scope.report_doubts.reduce(scope.with_isolated_side_tables) do |acc, ((mark, kind, name), types)|
            next acc if mark != KIND || !reads.include?(name) || scope.public_send(kind, name).nil?

            acc.public_send(BUILDERS.fetch(kind), name, Type::Combinator.union(*types))
          end
        end
      end

      def reads_marked?(node, scope)
        return false if node.nil?

        Source::NodeWalker.each(node).any? do |read|
          case read
          when Prism::LocalVariableReadNode then kept(scope, :local, read.name)
          when Prism::ItLocalVariableReadNode then kept(scope, :local, :it)
          when Prism::InstanceVariableReadNode then kept(scope, :ivar, read.name)
          end
        end
      end
      private_class_method :immutable?, :reads_marked?, :restored
    end
  end
end
