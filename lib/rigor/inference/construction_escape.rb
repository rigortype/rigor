# frozen_string_literal: true

require "prism"
require_relative "../source/node_walker"
require_relative "../source/node_children"
require_relative "../source/literals"
require_relative "../typing_state"
require_relative "../memo_audit"
require_relative "../effects/object_effects"

module Rigor
  module Inference
    # Issue #2555 L3 — which locals of a body may have ESCAPED, so a write to them never carries the `:synthesised`
    # construction fact ({Scope#construction_fact?}).
    #
    # The fact lets the mutation seams re-grow a carrier without the `Dynamic[top]` floor, and the floor existed
    # because a store the seam does not see leaves the carrier stale. A store reaches a local's object unseen only
    # through another holder of it, and almost any position can make one: an alias, a container, an argument (a
    # constructor or an attribute writer keeps it, `Array(a)` and `ident(a)` return it), a call that returns the
    # receiver for some class (`Set#merge`, `a.each`), or a method the project defines. So every reference escapes
    # unless it is in one of these positions:
    #
    # - the receiver of a call on the per-class {READERS} list, which neither returns, keeps nor mutates its receiver,
    #   or of a {BLOCK_READERS} call given a literal block or a Symbol block argument (135-S2, #3719): without a block
    #   it answers an Enumerator that holds the receiver;
    # - the receiver of an {ITERATORS} call or of a mutator the seams model ({.mutators_for}), with the call's value
    #   discarded;
    # - the body's value position (its last statement, or `return a`), after which nothing in the body runs;
    # - a bare read whose value is discarded.
    #
    # A listed name the project defines anywhere (a reopen, a prepended or included module, a refinement, any
    # class at all) escapes all the same ({.project_defines?}). Every argument position escapes, and so does
    # any reference inside a block or lambda, a write whose value is used (`a = b = …`), and every local of a
    # body that reaches the frame reflectively: a call of `binding`, `eval`, `local_variable_get`,
    # `local_variable_set`, `instance_variable_set` or a string-form `instance_eval` / `class_eval` /
    # `module_eval`, a `send` / `__send__` / `public_send` dispatch whose first argument is one of those names
    # as a literal Symbol or String, or a `TOPLEVEL_BINDING` reference.
    # The scan is flow insensitive and runs once per body, so an escape anywhere drops the fact for the whole body:
    # the conservative direction, since without the fact the seams answer as before. A nested `def` or class body is
    # scanned too, though its locals are its own; a same-named local there can only over-report an escape.
    module ConstructionEscape
      CLASSES = %w[Array Hash Set].freeze

      # The calls that answer a value other than the receiver, keep no reference to it, and change nothing in it.
      READERS = Ractor.make_shareable(Rigor::Effects::ObjectEffects.sets_by_class(:construction_readers))

      # The {READERS} only in their block form: without a block each answers an Enumerator that holds the receiver.
      BLOCK_READERS = Ractor.make_shareable(Rigor::Effects::ObjectEffects.sets_by_class(:construction_block_readers))

      # The calls that answer the receiver itself and yield only its members: safe with their value discarded.
      ITERATORS = Ractor.make_shareable(Rigor::Effects::ObjectEffects.sets_by_class(:construction_iterators))

      # Calls that read or rebind the frame's locals by name: one anywhere in a body escapes every local in it.
      FRAME_CALLS = %i[binding eval local_variable_get local_variable_set instance_variable_set].to_set.freeze
      STRING_EVAL_CALLS = %i[instance_eval class_eval module_eval].to_set.freeze
      # The spellings that reach a {FRAME_CALLS} or {STRING_EVAL_CALLS} name through a literal Symbol or String
      # argument (`send(:eval, …)`, `send("eval", …)`).
      SEND_CALLS = %i[send __send__ public_send].to_set.freeze

      CLOSURES = [Prism::BlockNode, Prism::LambdaNode].freeze
      LOCAL_REFERENCES = [
        Prism::LocalVariableReadNode, Prism::LocalVariableWriteNode, Prism::LocalVariableOperatorWriteNode,
        Prism::LocalVariableOrWriteNode, Prism::LocalVariableAndWriteNode, Prism::LocalVariableTargetNode
      ].freeze
      LOCAL_WRITES = [
        Prism::LocalVariableWriteNode, Prism::LocalVariableOperatorWriteNode, Prism::LocalVariableOrWriteNode,
        Prism::LocalVariableAndWriteNode
      ].freeze
      ALL = :all
      EMPTY_CALLS = Set.new.freeze
      # ADR-129 WD1 — a run-scoped Memo, emptied when a run ends so a long-lived process never serves a verdict from
      # a body an earlier run parsed: keyed by body node, the only input of the scan.
      CACHE = TypingState.memo(
        :construction_escape,
        run_scoped: true, audit: "construction escape",
        reason: "keyed by the body node; the escape scan is a pure function of the body"
      )
      private_constant :CLOSURES, :LOCAL_REFERENCES, :LOCAL_WRITES, :ALL, :EMPTY_CALLS, :CACHE,
                       :STRING_EVAL_CALLS, :SEND_CALLS

      # One body's answer: per name, ALL or the classes it escapes as, and the calls the scan admitted on it.
      Result = Data.define(:escapes, :calls)
      private_constant :Result

      module_function

      # True when the local `name`, bound to a carrier of `class_name`, may escape somewhere in `body`, or when
      # `body` is unknown. `scope` answers whether the project defines one of the admitted calls on the class
      # ({.project_defines?}).
      def escaped?(body, name, class_name, scope)
        return true if body.nil? || class_name.nil?

        result = escape_scan(body)
        return true if result.equal?(ALL)

        reason = result.escapes[name]
        return true if !reason.nil? && (reason.equal?(ALL) || reason.include?(class_name))

        result.calls.fetch(name, EMPTY_CALLS).any? { |call| project_defines?(scope, class_name, call) }
      end

      # Whether the project defines a method named `call` anywhere ({Scope#project_method_name?}): on any class or
      # module, instance or singleton side, in a `refine` block, in any file. An admitted call of such a name escapes
      # the local whatever the receiver's class, because a prepended or included module, a refinement or a reopen can
      # put that name on Array, Hash or Set, and telling which owner reaches the receiver is not worth the precision
      # it buys: without the fact the seams answer as before. When no def is found the def-node lookup on the class
      # itself still runs, so an incremental run records the missing `Array#size` and a later reopen re-analyses
      # this file.
      def project_defines?(scope, class_name, call)
        scope.project_method_name?(call) || !scope.user_def_for(class_name, call).nil?
      end

      # The receiver mutators the seams model for `class_name` ({MutationWidening}, {HashLookupMutation},
      # {SetMutation}).
      def mutators_for(class_name)
        case class_name
        when "Array" then MutationWidening::ARRAY_MUTATORS
        when "Hash" then MutationWidening::HASH_MUTATORS | HashLookupMutation::MUTATORS
        else SetMutation::MUTATORS
        end
      end

      # {.scan} of `body`, memoised for the run.
      def escape_scan(body)
        return scan(body) if MemoAudit.enabled? && MemoAudit.suspended?

        table = TypingState.current.weak_key_map(CACHE)
        stored = table[body]
        return table[body] = MemoAudit.key_audit("construction escape") { scan(body) } if stored.nil?

        MemoAudit.check("construction escape", stored, body) { scan(body) }
      end

      def scan(body)
        escapes = {}
        calls = {}
        Source::NodeWalker.each_with_ancestors(body) do |node, ancestors|
          return ALL if frame_access?(node)
          next unless LOCAL_REFERENCES.any? { |k| node.is_a?(k) }

          record(escapes, calls, node, ancestors)
        end
        Result.new(escapes: escapes.freeze, calls: calls.freeze)
      end

      def record(escapes, calls, node, ancestors)
        name = node.name
        call = receiver_call(node, ancestors)
        unsafe =
          if call
            unsafe_classes(call, ancestors).tap { |u| (calls[name] ||= Set.new) << call.name if u.size < CLASSES.size }
          else
            escape_reference?(node, ancestors) ? CLASSES : []
          end
        return if unsafe.empty? || escapes[name].equal?(ALL)

        escapes[name] = unsafe.size == CLASSES.size ? ALL : (escapes[name] || Set.new).merge(unsafe)
      end

      # A node that reaches the frame's locals by name: a {FRAME_CALLS} or string-eval call, a `send`-family
      # dispatch on a literal frame-call name (`send(:eval, …)`), or a `TOPLEVEL_BINDING` reference under any
      # qualification (a project's own `X::TOPLEVEL_BINDING` escapes too, costing only precision), whose
      # `local_variable_get` / `local_variable_set` reads and rebinds the top frame.
      def frame_access?(node)
        case node
        when Prism::CallNode then frame_call_name?(node)
        when Prism::ConstantReadNode, Prism::ConstantPathNode then node.name == :TOPLEVEL_BINDING
        else false
        end
      end

      def frame_call_name?(node)
        name = node.name
        return true if FRAME_CALLS.include?(name)
        return true if STRING_EVAL_CALLS.include?(name) && !node.arguments.nil?
        return false unless SEND_CALLS.include?(name)

        arguments = node.arguments&.arguments
        return false if arguments.nil? || arguments.empty?

        dispatched = Source::Literals.symbol_or_string(arguments.first)
        FRAME_CALLS.include?(dispatched) ||
          (STRING_EVAL_CALLS.include?(dispatched) && arguments.size > 1)
      end

      # The call a read outside any closure is the receiver of, or nil.
      def receiver_call(node, ancestors)
        return nil unless node.is_a?(Prism::LocalVariableReadNode) && !in_closure?(ancestors)

        parent = ancestors.last
        parent if parent.is_a?(Prism::CallNode) && parent.receiver.equal?(node)
      end

      # The classes for which `call` on the local may hand it on.
      def unsafe_classes(call, ancestors)
        discarded = !value_used?(ancestors, ancestors.size - 2, call)
        CLASSES.reject do |class_name|
          READERS.fetch(class_name).include?(call.name) ||
            (given_block?(call) && BLOCK_READERS.fetch(class_name).include?(call.name)) ||
            (discarded && (ITERATORS.fetch(class_name).include?(call.name) ||
                           mutators_for(class_name).include?(call.name)))
        end
      end

      # Whether `call` surely runs with a block: a literal one, or a Symbol block argument (`&:name`). Any other block
      # argument may be `nil`, which leaves the blockless form.
      def given_block?(call)
        block = call.block
        block.is_a?(Prism::BlockNode) ||
          (block.is_a?(Prism::BlockArgumentNode) && block.expression.is_a?(Prism::SymbolNode))
      end

      def in_closure?(ancestors)
        ancestors.any? { |a| CLOSURES.any? { |k| a.is_a?(k) } }
      end

      # Whether a reference that is no call's receiver may hand the object on.
      def escape_reference?(node, ancestors)
        return true if in_closure?(ancestors)
        return value_used?(ancestors, ancestors.size - 1, node) if LOCAL_WRITES.any? { |k| node.is_a?(k) }
        return false unless node.is_a?(Prism::LocalVariableReadNode)

        parent = ancestors.last
        return false if parent.is_a?(Prism::ArgumentsNode) && ancestors[-2].is_a?(Prism::ReturnNode)

        !(parent.is_a?(Prism::StatementsNode) && !value_used?(ancestors, ancestors.size - 1, node))
      end

      # Whether the value of `node`, whose parent is `ancestors[index]`, reaches anything. The body's own value (its
      # last statement) is the return position, after which nothing in the body runs, so it reads as unused.
      def value_used?(ancestors, index, node)
        while index >= 0
          parent = ancestors[index]
          case parent
          when Prism::StatementsNode
            return false unless parent.body.last.equal?(node)
          when Prism::IfNode, Prism::UnlessNode, Prism::CaseNode, Prism::CaseMatchNode
            return true if parent.predicate.equal?(node)
          when Prism::WhenNode, Prism::InNode
            return true unless parent.statements.equal?(node)
          when Prism::WhileNode, Prism::UntilNode, Prism::EnsureNode
            return !parent.statements.equal?(node)
          when Prism::ElseNode, Prism::BeginNode, Prism::ParenthesesNode, Prism::ProgramNode, Prism::RescueNode
            nil
          else
            return true
          end
          node = parent
          index -= 1
        end
        false
      end
    end
  end
end
