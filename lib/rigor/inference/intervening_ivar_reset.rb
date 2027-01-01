# frozen_string_literal: true

require "prism"

require_relative "../type"
require_relative "operand_ivar_rewrites"
require_relative "reflective_ivar_write"
require_relative "refined_dispatch/own_method"
require_relative "self_call_ivar_writes"
require_relative "unknown_store_widening"

module Rigor
  module Inference
    # The intervening-call reset of instance variables. An implicit-self or `self.` call may write any instance
    # variable of `self`, so past one each instance variable whose binding is narrower than its class-ivar seed reads
    # the union of the two again; a call proven to write only some ({SelfCallIvarWrites.of}, issue #1596) widens only
    # those. A call on another receiver cannot reach `self`'s instance variables and widens nothing.
    #
    # {.widen} is the reset itself, which the statement evaluator applies past a statement call
    # (`StatementEvaluator#invalidate_ivars_for_intervening_call`). Issue #1963 — {.after_operand} applies it past
    # the calls in a condition operand, where a narrowing an earlier operand or clause made would otherwise survive
    # them: `if @x.nil? && reset!` read `@x` as `nil` in the body although `reset!` assigns it.
    module InterveningIvarReset
      # Nodes whose body does not run where it is written, or runs on another `self`: a `def`, and a class,
      # module or `class << …` body, where `@x` is the class's own instance variable.
      NON_RUNNING_NODES = [Prism::DefNode, Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode].freeze
      # Issue #1402 — the nodes that run code the program does not show on `self`'s behalf: `yield` runs the
      # method's block, and `super` the superclass's method on `self`.
      UNKNOWN_CODE_NODES = [Prism::YieldNode, Prism::SuperNode, Prism::ForwardingSuperNode].freeze
      # Issue #1402 — the names of a proc's call (`blk.call`, `blk.()`, `blk.yield`), which runs the block the method
      # was given as `yield` does.
      PROC_CALL_NAMES = Set[:call, :yield].freeze
      # Issue #1402 — the calls whose block runs with `self` bound to the receiver: on a receiver that is provably
      # another object ({.foreign_self_block?}), an instance variable the block writes, and a method it calls
      # without a receiver, are that object's.
      SELF_REBINDING_BLOCK_CALLS = Set[
        :instance_eval, :instance_exec, :class_eval, :class_exec, :module_eval, :module_exec, :define_method,
        :define_singleton_method
      ].freeze
      # The classes whose instances may be a class or module object: a `self` of one of them may be the receiver of
      # `Foo.class_eval`, and an instance of one of them may be a `self` that is a class object.
      CLASS_OBJECT_CLASSES = Set["Class", "Module", "Object", "BasicObject"].freeze
      private_constant :NON_RUNNING_NODES, :UNKNOWN_CODE_NODES, :PROC_CALL_NAMES, :SELF_REBINDING_BLOCK_CALLS,
                       :CLASS_OBJECT_CLASSES

      module_function

      # True when `node` is a call that may write `self`'s instance variables: an implicit-self or `self.` call
      # ({.self_call?}). Issue #1402 — and a `yield`, a `super`, or a proc's call on a local ({.proc_call?}), which
      # run code the program does not show; {SelfCallIvarWrites.of} proves no write set for any of them.
      def candidate?(node)
        return true if UNKNOWN_CODE_NODES.any? { |klass| node.is_a?(klass) }
        return false unless node.is_a?(Prism::CallNode)

        self_call?(node) || proc_call?(node)
      end

      # Whether `node`, a call, has no receiver or `self` as its receiver.
      def self_call?(node)
        receiver = node.receiver
        receiver.nil? || receiver.is_a?(Prism::SelfNode)
      end

      # Issue #1402 — `blk.call` / `blk.()` / `blk.yield` on a local: the method's own `&blk`, or a proc it was
      # handed, runs code that may call back into `self`, as `yield` does. Read by name, since an unannotated
      # `&blk` binds `Dynamic`.
      def proc_call?(node)
        PROC_CALL_NAMES.include?(node.name) && node.receiver.is_a?(Prism::LocalVariableReadNode)
      end

      # Issue #1402 — whether `call_node`'s block runs on an object that is provably not `self`: a
      # {SELF_REBINDING_BLOCK_CALLS} call whose receiver, typed in `scope`, cannot be `self` ({.other_object?}).
      # A receiver that may be `self` at run time (`obj = self; obj.instance_eval { … }`, a block parameter, an
      # `Object` or `Dynamic` value, a class the analysis cannot order against `self`'s) is not foreign.
      def foreign_self_block?(call_node, scope)
        return false unless call_node.is_a?(Prism::CallNode) && SELF_REBINDING_BLOCK_CALLS.include?(call_node.name)
        return false if self_call?(call_node)

        other_object?(scope.type_of(call_node.receiver), scope)
      rescue StandardError
        false
      end

      # Whether a value of `type` cannot be `scope`'s `self`. Only an instance method of a class answers: `self` is
      # then an instance of that class (one other than `Class`, `Module`, `Object` and `BasicObject`, and no module,
      # declared in source or RBS), and a class object (`Singleton[X]`: `self.class`, a constant naming a class or
      # module) is not one. Where `self` is a class object, or a module's instance (`module_function`, `extend
      # self`), any receiver may be `self` — a subclass, the module itself — and none is foreign. An instance
      # receiver is never foreign: its class may be a subclass of `self`'s that the environment cannot order.
      def other_object?(type, scope)
        self_type = scope.self_type
        return false unless self_type.is_a?(Type::Nominal) && plain_class?(self_type.class_name, scope)

        type.is_a?(Type::Singleton)
      end

      # Whether `class_name` names a class whose instances are no class or module object, and not a module.
      def plain_class?(class_name, scope)
        name = class_name.to_s.delete_prefix("::")
        !CLASS_OBJECT_CLASSES.include?(name) && !RefinedDispatch::OwnMethod.module_name?(scope, name) &&
          !module_subclass?(name, scope)
      end

      # Whether `name` may be a subclass of `Module` (`class Meta < Module`), whose instance is a module object.
      # Read off the class's instance `Scope::ResolutionChain`, which resolves a superclass written relative to the
      # subclass's namespace (`class Meta < Base` in `module NS`) as Ruby does: true when an entry is one the
      # environment orders `:subclass` or `:equal` to `Module` (`Module` itself, `Class`, a project class whose
      # signature declares it, an external superclass), when an external superclass names no class the
      # environment knows (it may be `Module`), or when the chain is truncated or unsettled.
      def module_subclass?(name, scope)
        chain = Scope::ResolutionChain.for(scope, name, :instance, :methods)
        return true if chain.truncated? || chain.unsettled?

        environment = scope.environment
        chain.search(scope) { |entry| module_entry?(entry, environment) || nil } ? true : false
      end

      # Whether a chain entry makes the class a possible `Module` subclass: a project entry {.module_like?}, or an
      # external superclass that names no class the environment knows, or one {.module_like?}. An external mixin
      # (`include Enumerable`) does not.
      def module_entry?(entry, environment)
        return module_like?(entry.name.to_s, environment) unless entry.external?
        return false unless entry.superclass_edge

        known = entry.candidates.map { |candidate| candidate.to_s.delete_prefix("::") }
                     .select { |candidate| environment.class_known?(candidate) }
        known.empty? || known.any? { |candidate| module_like?(candidate, environment) }
      end

      def module_like?(name, environment)
        %i[subclass equal].include?(environment.class_ordering(name, "Module"))
      end
      private_class_method :plain_class?, :module_subclass?, :module_entry?, :module_like?

      # `scope` past the calls in a statement call's receiver and arguments, none of which reset anything by itself:
      # issue #1402 — a `yield`, a `super` or a proc's call (`@items << yield`, `log(blk.call)`, `items.each(&blk)`)
      # widens every narrowed name; issue #4501 — an implicit-self or `self.` call (`$stdout.puts(reset)`,
      # `[reset].size`) widens the names it may write. Both widen as {.after_operand} does past a condition's calls,
      # but for the `nil` a self-call is not seen to write ({OperandIvarRewrites.without_unseen_nil}).
      def after_operands(call_node, scope)
        return scope unless narrowed_ivars?(scope)

        block = call_node.block if call_node.block.is_a?(Prism::BlockArgumentNode)
        operands = [call_node.receiver, call_node.arguments, block].compact
        calls = operands.flat_map { |operand| candidate_calls(operand, false, scope) }
                        .reject { |call| OperandIvarRewrites.identity_call?(call, scope) }
        calls << block if block&.expression.is_a?(Prism::LocalVariableReadNode)
        return scope if calls.empty?

        widened = widen_past(calls, scope, kept: OperandIvarRewrites.after_all(operands, calls))
        return widened if calls.any? { |call| call.equal?(block) || unknown_code?(call) }

        OperandIvarRewrites.without_unseen_nil(scope, widened, calls)
      end

      # Issue #1402 — `scope` past a call on another receiver whose literal block may make a {.candidate?} call
      # (`[1].each { reset }`, `items.each { yield }`): {.widen} over the names those calls may write, as
      # {.after_operand} widens past the calls in a condition. In a block that runs on another object
      # ({.foreign_self_block?}) only a `yield`, a `super` or a proc's call counts: its implicit-self calls are that
      # object's, while the method's block runs as it always does. A literal-name
      # `instance_variable_set` on `self` ({ReflectiveIvarWrite.literal_name}) writes the one ivar it names, which
      # the block's captured-binding write-back already joins, so it is not counted.
      def after_block(call_node, scope)
        block = call_node.block
        return scope unless block.is_a?(Prism::BlockNode)
        return scope unless narrowed_ivars?(scope)

        calls = []
        if foreign_self_block?(call_node, scope)
          collect_calls(block, false, calls, scope, unknown_only: true)
        else
          collect_calls(block, false, calls, scope)
          calls.reject! { |call| ReflectiveIvarWrite.literal_name(call) }
        end
        return scope if calls.empty?

        widen_past(calls, scope)
      end

      # {.widen} past `calls`, under `mark: true`, over the names they are proven to write and the contents they are
      # proven to mutate ({.proven_effects}), or over every name when one of them is not proven. A name in `kept` is
      # one no call writes last.
      def widen_past(calls, scope, kept: Set.new)
        widen(scope, mark: true) do
          effects = proven_effects(calls, scope)
          next effects if kept.empty?
          next class_ivar_seed(scope).keys.to_set - kept if effects.nil?

          effects.with(written: effects.written - kept)
        end
      end
      private_class_method :widen_past

      # `scope` with each instance variable narrowed below its class-ivar seed widened back over the seed. The block
      # answers the names the call may write, or nil for any; it runs at most once, and only when an instance
      # variable is narrowed, since a proof costs a read of the callee. An instance variable whose binding carries
      # the declaration mark keeps it (issue #1889). With `mark: true` a binding whose narrowing had ruled `nil` out
      # takes the mark when widened, so a `nil` only the seed brings back is not fuel for
      # `call.possible-nil-receiver` (ADR-58), as a declared one is not. A narrowing that kept `nil`
      # (`return if @tag`, `@tag.nil?`) widens unmarked, so a read the program really makes on `nil` still reports.
      # Issue #2039 — `mark: :unproven` marks as `mark: true` does only when the block answers nil (no write set is
      # proven) and `direct_writes` (called at most once, answering a `Set`) does not name the variable: a call
      # proven to write it, or whose callee visibly assigns it a possibly-nil value ({DirectIvarWrites}), widens it
      # unmarked.
      #
      # Issue #3340 — the block may answer a {SelfCallIvarWrites::Effects} in place of the names, whose `mutated`
      # (`{ name => [call, ...] }`) names the instance variables a proven call mutates in place without writing
      # them. Such a binding keeps its narrowing, the call having rebound nothing, and takes each call's unknown
      # store ({UnknownStoreWidening.widen}), which forgets what the binding said about the object's contents:
      # `return if @xs.empty?; reset!` leaves `@xs` an `Array[String]` when `reset!` runs `@xs.clear`.
      def widen(scope, mark: false, direct_writes: nil)
        seed = class_ivar_seed(scope)
        return scope if seed.nil? || seed.empty?

        computed = false
        writes = nil
        mutated = nil
        direct = lazy_set(direct_writes)
        seed.reduce(scope) do |widened, (name, seed_type)|
          local_type = scope.ivar(name)
          next widened if local_type.nil? || local_type == seed_type

          unless computed
            writes = yield
            computed = true
            if writes.is_a?(SelfCallIvarWrites::Effects)
              mutated = writes.mutated
              writes = writes.written
            end
          end
          next widen_mutated(widened, name, local_type, mutated) if writes && !writes.include?(name)

          joined = Type::Combinator.union(local_type, seed_type)
          widened = widened.with_ivar(name, joined)
          marked = widen_marks?(mark, writes, direct, name, local_type) || scope.declaration_sourced?(:ivar, name)
          marked ? widened.seed_declaration_sourced_ivar(name, joined) : widened
        end
      end

      # Whether {.widen} stamps the declaration mark on `name`'s binding, narrowed to `local_type`: one whose
      # narrowing ruled `nil` out, under `mark: true`, or under `mark: :unproven` when no write set is proven
      # (`writes` nil) and the callee does not visibly write it (`direct`).
      def widen_marks?(mark, writes, direct, name, local_type)
        return false unless mark && nil_free?(local_type)

        mark != :unproven || (writes.nil? && !direct.call.include?(name))
      end

      # `scope` with the instance variable `name`, bound to `local_type`, at the unknown store of each call
      # `mutated` names for it; `scope` itself when it names none or no store widens the binding.
      def widen_mutated(scope, name, local_type, mutated)
        sites = mutated&.[](name)
        return scope if sites.nil?

        widened = UnknownStoreWidening.widen(local_type, sites)
        widened == local_type ? scope : scope.with_ivar(name, widened)
      end
      private_class_method :widen_marks?, :widen_mutated

      # A callable answering `callable`'s `Set`, computed on the first call; an empty one when `callable` is nil.
      def lazy_set(callable)
        value = nil
        -> { value ||= callable ? callable.call : Set.new }
      end
      private_class_method :lazy_set

      # Issue #1963 — `scope` past the calls `node`, a condition operand, makes: {.widen} over the names every
      # candidate call in it may write, or every name when one of them is not proven. A call's literal block may run,
      # so its calls count; a `def`, a class or module body and (unless `run_lambdas`) a lambda literal run nothing
      # on this `self` there.
      #
      # A binding whose narrowing ruled `nil` out takes the declaration mark when widened ({.widen}'s `mark:`): the
      # reset forgets the narrowing without making the variable newly nil-reportable, since a call the proof cannot
      # clear is far more often one that leaves the variable alone (`if @tag && items.any?` then `t = @tag;
      # t.upcase`) than one that assigns `nil`. A `when` test passes `run_lambdas: true`, since its `===` runs a
      # lambda literal's body.
      def after_operand(node, scope, run_lambdas: false)
        return scope unless narrowed_ivars?(scope)

        calls = candidate_calls(node, run_lambdas, scope)
        return scope if calls.empty?

        widen_past(calls, scope)
      end

      # Whether a candidate call in `node` may write the instance variable `name`. A `when` test passes
      # `run_lambdas: true`, since its `===` runs a lambda literal's body. A write to it in `node` is the caller's
      # to check.
      def may_write?(node, name, scope, run_lambdas: false)
        calls = candidate_calls(node, run_lambdas, scope)
        return false if calls.empty?

        proven = proven_writes(calls, scope)
        proven.nil? || proven.include?(name)
      end

      # The union of the names each call may write ({SelfCallIvarWrites.of}), or nil when one is not proven.
      def proven_writes(calls, scope) = proven_effects(calls, scope)&.written

      # The {SelfCallIvarWrites::Effects} of `calls` together, or nil when one is not proven.
      def proven_effects(calls, scope)
        written = Set.new
        mutated = {}
        calls.each do |call|
          effects = SelfCallIvarWrites.effects(call, scope)
          return nil if effects.nil?

          written.merge(effects.written)
          effects.mutated.each { |name, sites| (mutated[name] ||= []).concat(sites) }
        end
        SelfCallIvarWrites::Effects.new(written: written, mutated: mutated)
      end

      # The candidate calls under `node`, in source order.
      def candidate_calls(node, run_lambdas, scope)
        found = []
        collect_calls(node, run_lambdas, found, scope)
        found
      end

      # Issue #1402 — with `unknown_only: true` only the `yield`s, `super`s and proc calls ({.unknown_code?}) count,
      # wherever they sit. A block that runs on another object ({.foreign_self_block?}) is read that way: its
      # implicit-self calls are that object's, while the method's block runs as anywhere else.
      def collect_calls(node, run_lambdas, found, scope, unknown_only: false)
        return unless node.is_a?(Prism::Node)
        return if NON_RUNNING_NODES.any? { |klass| node.is_a?(klass) }
        return if !run_lambdas && node.is_a?(Prism::LambdaNode)

        found << node if unknown_only ? unknown_code?(node) : candidate?(node)
        node.compact_child_nodes.each do |child|
          foreign = !unknown_only && child.is_a?(Prism::BlockNode) && foreign_self_block?(node, scope)
          collect_calls(child, run_lambdas, found, scope, unknown_only: unknown_only || foreign)
        end
      end
      private_class_method :collect_calls

      # Issue #1402 — a `yield`, a `super` or a proc's call ({.proc_call?}).
      def unknown_code?(node)
        UNKNOWN_CODE_NODES.any? { |klass| node.is_a?(klass) } || (node.is_a?(Prism::CallNode) && proc_call?(node))
      end
      private_class_method :unknown_code?

      def nil_free?(type)
        Narrowing.narrow_non_nil(type) == type
      end
      private_class_method :nil_free?

      # Whether any instance variable is bound narrower than its class-ivar seed: the only state {.widen} changes.
      def narrowed_ivars?(scope)
        seed = class_ivar_seed(scope)
        return false if seed.nil? || seed.empty?

        seed.any? do |name, seed_type|
          local_type = scope.ivar(name)
          !local_type.nil? && local_type != seed_type
        end
      end
      private_class_method :narrowed_ivars?

      def class_ivar_seed(scope)
        self_type = scope.self_type
        class_name =
          case self_type
          when Type::Nominal, Type::Singleton then self_type.class_name
          end
        class_name && scope.class_ivars_for(class_name)
      end
      private_class_method :class_ivar_seed
    end
  end
end
