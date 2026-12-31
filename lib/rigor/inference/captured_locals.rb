# frozen_string_literal: true

require "prism"

require_relative "../source/node_walker"
require_relative "block_parameter_binder"
require_relative "element_read_widening"
require_relative "handed_locals"
require_relative "index_write_widening"
require_relative "intervening_ivar_reset"
require_relative "mutation_widening"
require_relative "optimistic_origin"
require_relative "receiver_alias"
require_relative "reflective_ivar_write"
require_relative "unknown_store_widening"

module Rigor
  module Inference
    # The outer locals a block body can REBIND — the one name set that ADR-56's captured-local write-back
    # (`StatementEvaluator#write_back_block_captures`), the escaping-block narrowing drop
    # (`StatementEvaluator#drop_captured_narrowing`) and issue #587's per-element fold
    # (`ExpressionTyper#per_element_captured_bindings`) all key on. It lives in one place so the three
    # cannot disagree about what "captured" means.
    #
    # A write counts across every local-write form — plain `=` (`LocalVariableWriteNode`), the operator /
    # `||=` / `&&=` compound forms, and a multi-assign target (`x, y = …` → `LocalVariableTargetNode` under
    # a `MultiWriteNode`) — at ANY depth: a block is a closure, so a write inside a nested block binds the
    # same outer variable. Block-introduced names (parameters, numbered parameters, `;`-locals), names
    # not bound in the outer scope, a write a nested block's own parameter or block-local shadows, and a
    # write inside a nested `def` or class body ({.outer_local?}) are excluded; a write to any of them is
    # not a captured rebind of an outer variable.
    #
    # All three also ask for the instance variables and class variables the body rebinds (`outliving: true`). The
    # per-element fold asks for every other binding that outlives an iteration as well (`non_locals: true`): the
    # globals the body rebinds, and the instance variable behind an attribute setter it calls on `self`. Names
    # keep their sigil, so a map over every kind never collides, and {.bound_type} / {.bind} reach each name
    # through its own kind of binding.
    #
    # {.content_mutations} is the sibling set on the same terms: the captured outer locals the body mutates
    # IN PLACE rather than rebinds, which the rebind set cannot see and the per-element fold needs as well.
    module CapturedLocals # rubocop:disable Metrics/ModuleLength
      LOCAL_WRITE_NODES = Set[
        Prism::LocalVariableWriteNode,
        Prism::LocalVariableOperatorWriteNode,
        Prism::LocalVariableOrWriteNode,
        Prism::LocalVariableAndWriteNode,
        Prism::LocalVariableTargetNode
      ].freeze

      # The write forms of the bindings other than locals that outlive an iteration: instance variables, class
      # variables and globals.
      NON_LOCAL_WRITE_NODES = Set[
        Prism::InstanceVariableWriteNode,
        Prism::InstanceVariableOperatorWriteNode,
        Prism::InstanceVariableOrWriteNode,
        Prism::InstanceVariableAndWriteNode,
        Prism::InstanceVariableTargetNode,
        Prism::ClassVariableWriteNode,
        Prism::ClassVariableOperatorWriteNode,
        Prism::ClassVariableOrWriteNode,
        Prism::ClassVariableAndWriteNode,
        Prism::ClassVariableTargetNode,
        Prism::GlobalVariableWriteNode,
        Prism::GlobalVariableOperatorWriteNode,
        Prism::GlobalVariableOrWriteNode,
        Prism::GlobalVariableAndWriteNode,
        Prism::GlobalVariableTargetNode
      ].freeze

      # The call forms that invoke an attribute setter: `self.w = v`, the compound `self.w += v` / `||=` / `&&=`,
      # and a multi-assign target `self.w, x = …`.
      SETTER_CALL_NODES = Set[
        Prism::CallNode, Prism::CallOperatorWriteNode, Prism::CallOrWriteNode, Prism::CallAndWriteNode,
        Prism::CallTargetNode
      ].freeze
      private_constant :SETTER_CALL_NODES

      # An attribute writer's name: an identifier followed by `=`. `==`, `!=`, `<=`, `>=`, `===` and `[]=` are
      # not setters.
      SETTER_NAME = /\A[A-Za-z_]\w*=\z/
      private_constant :SETTER_NAME

      # The binding the per-element fold lays under a block's parameters: each name's type across iterations, and
      # the optimistic nil-freeness mark an iteration's own rebind gave it, which {.bind} adds to the one the
      # call site already holds — as `Scope#join` unions the marks of the scopes it joins. `repeated` is the
      # `RepeatedOrWrites::Marks` of the index `||=` sites whose slot an earlier run may have filled, marked on the
      # same scope: those of the per-element fold's `position`, or every site when no position is given.
      Bindings = Data.define(:types, :marks, :repeated) do
        def names = types.keys

        def lay(scope, position: nil)
          bound = types.reduce(scope) do |acc, (name, type)|
            CapturedLocals.bind(acc, name, type, optimistic: marks[name])
          end
          bound.with_repeated_or_writes(repeated.at(position))
        end
      end

      # The empty answers, shared: every block-bearing call's return pass asks both questions, and nearly every
      # body answers nothing to either.
      NO_NAMES = [].freeze
      NO_SITES = {}.freeze
      private_constant :NO_NAMES, :NO_SITES

      module_function

      # @param base_scope — the call-site scope the block closes over.
      # @param outliving — also collect the instance variables and class variables the body rebinds. Neither is
      #   captured — the block shares the caller's `self`, and a class variable resolves lexically — but each
      #   outlives an iteration, and the call, exactly as a captured local does. Each counts on the same terms as a
      #   local (every write form, any depth, bound in `base_scope`), except that an ivar still on its class-wide
      #   binding does not: ADR-58's declaration seed is the union of every write in the class, this body's
      #   included, so nothing the body stores can move it, and rebinding it would only drop the declaration mark
      #   that keeps its nil from being diagnostic fuel. Issue #3122 — a class variable counted only under
      #   `non_locals:`, so `@@n = 0; [1, 2].each { |x| @@n += x }` left `@@n` on `0` after the call. A global still
      #   does not count here (issues #3789, #3794).
      #   Issue #1402 — an instance variable written in a nested block that runs on an object provably not `self`
      #   (`Other.class_eval { @x = 1 }`, {InterveningIvarReset.foreign_self_block?}, its receiver typed in
      #   `base_scope`) is that object's, and does not count; one on a receiver that may be `self` does. A class
      #   variable or global written there counts as anywhere else: Ruby resolves a class variable lexically, and
      #   a global is the same one whatever `self` is. A nested `def` runs only when called; it still counts,
      #   because a call to it inside the body writes this one.
      # @param foreign_self — the block itself runs on an object provably not `self`
      #   ({InterveningIvarReset.foreign_self_block?} of its call): no instance variable it writes is the caller's.
      #   Its locals, class variables and globals still count.
      # @param non_locals — the per-element fold's superset of `outliving`: the globals the body rebinds count too,
      #   on the same terms, and so does an attribute setter called on `self` (`self.w = v`)
      #   as a rebind of the instance variable it is named after, `@w`: the `attr_writer` / `attr_accessor`
      #   convention stores there, and no write node shows it. A hand-written setter storing elsewhere is not
      #   seen.
      # @param body — the code read in place of the block's own body, under the names the block introduces: a lambda's
      #   parameter defaults (#4362).
      # @return the captured names the body writes, each once, in first-write order.
      def writes(block_node, base_scope, outliving: false, non_locals: false, foreign_self: false,
                 body: block_node.body)
        return NO_NAMES if body.nil?

        introduced = nil
        names = nil
        outliving ||= non_locals
        Source::NodeWalker.each_with_ancestors(body) do |descendant, ancestors|
          if LOCAL_WRITE_NODES.include?(descendant.class)
            name = captured_local_write(descendant, ancestors, base_scope) do
              introduced ||= introduced_locals(block_node)
            end
            (names ||= []) << name if name
          elsif outliving
            found = outliving_writes(descendant, ancestors, base_scope, non_locals, foreign_self)
            (names ||= []).concat(found) unless found.empty?
          end
        end
        names ? names.uniq : NO_NAMES
      end

      # The non-local names `node` writes ({.reflective_unknown_ivars} for an `instance_variable_set` on `self` whose
      # target no literal names, then {.rebindable_outliving_write}), less the instance variables when the write
      # runs on an object provably not `self` (`foreign_self`, or a nested block {.under_foreign_self_block?}).
      def outliving_writes(node, ancestors, base_scope, non_locals, foreign_self)
        found = ReflectiveIvarWrite.unknown_target?(node) ? reflective_unknown_ivars(base_scope) : NO_NAMES
        written = rebindable_outliving_write(node, base_scope, non_locals)
        return found if written.nil? && found.empty?

        names = written ? found + [written] : found
        return names unless foreign_self || under_foreign_self_block?(ancestors, base_scope)

        names.reject { |name| ivar_name?(name) }
      end

      # Issue #1402 — whether a block on the path `ancestors` runs on an object provably not `self`: its call is a
      # {InterveningIvarReset.foreign_self_block?}, the receiver typed in `base_scope`.
      def under_foreign_self_block?(ancestors, base_scope)
        (1...ancestors.size).any? do |index|
          child = ancestors[index]
          parent = ancestors[index - 1]
          child.is_a?(Prism::BlockNode) && parent.is_a?(Prism::CallNode) && parent.block.equal?(child) &&
            InterveningIvarReset.foreign_self_block?(parent, base_scope)
        end
      end

      # Issue #1889 — every ivar `base_scope` binds: an `instance_variable_set` on `self` whose target no literal
      # names ({ReflectiveIvarWrite.unknown_target?}) may write any of them. One on its ADR-58 declaration seed
      # counts too, since the census behind the seed sees no reflective write; {.bind} keeps its mark.
      def reflective_unknown_ivars(base_scope)
        base_scope.ivars.keys
      end

      def rebindable_outliving_write(node, base_scope, non_locals)
        name = outliving_write_name(node, non_locals)
        name if name && rebindable_non_local?(base_scope, name)
      end

      # The outer local a local-write node rebinds, or nil when the call site does not bind it, the write resolves
      # inside a nested block or `def` ({.outer_local?}), or the block introduces it (the block yields the
      # introduced set, computed only when needed).
      def captured_local_write(node, ancestors, base_scope)
        name = node.name
        return nil unless base_scope.locals.key?(name) && outer_local?(node, ancestors)

        yield.include?(name) ? nil : name
      end

      # The non-local `node` rebinds under `non_locals:` — or, without it, the instance or class variable a write node
      # names: no global and no attribute setter. A literal-name `instance_variable_set` on `self`
      # ({ReflectiveIvarWrite.literal_name}) is a write of that ivar under either.
      def outliving_write_name(node, non_locals)
        reflective = ReflectiveIvarWrite.literal_name(node)
        return reflective if reflective
        return non_local_write_name(node) if non_locals
        return nil unless NON_LOCAL_WRITE_NODES.include?(node.class)

        variable_kind(node.name) == :global ? nil : node.name
      end

      # The instance, class or global variable `node` rebinds, or nil when it rebinds none of them.
      def non_local_write_name(node)
        return node.name if NON_LOCAL_WRITE_NODES.include?(node.class)

        setter_ivar_name(node)
      end

      # `@w` for an attribute setter called on `self` (`self.w = …` and its compound and target forms), else nil.
      def setter_ivar_name(node)
        return nil unless SETTER_CALL_NODES.include?(node.class) && node.receiver.is_a?(Prism::SelfNode)

        setter = node.respond_to?(:write_name) ? node.write_name : node.name
        return nil unless SETTER_NAME.match?(setter)

        :"@#{setter.to_s.delete_suffix('=')}"
      end

      def rebindable_non_local?(scope, name)
        variable_kind(name) == :ivar ? rebindable_ivar?(scope, name) : !bound_type(scope, name).nil?
      end

      def rebindable_ivar?(scope, name)
        !scope.ivar(name).nil? && !scope.declaration_sourced?(:ivar, name)
      end

      # The binding `scope` holds for a name from {.writes}.
      def bound_type(scope, name)
        case variable_kind(name)
        when :ivar then scope.ivar(name)
        when :cvar then scope.cvar(name)
        when :global then scope.global(name)
        else scope.local(name)
        end
      end

      # `scope` with a name from {.writes} bound to `type`, keeping the name's optimistic nil-freeness mark
      # (issue #286). `Scope#with_local` / `#with_ivar` drop it as a fresh write should, but here `type`
      # stands for the binding across iterations, and a value that was nil-free only optimistically still is:
      # without the mark `x.nil?` folds to `false` where the runtime answers `true`. `optimistic` is a mark the
      # binding carries besides the one `scope` already holds — one an iteration's own rebind made. Class
      # variables and globals carry no mark. {OptimisticOrigin.carry_local_mark} owns the re-marking, and with
      # it the miss answer the mark records (issue #1302).
      def bind(scope, name, type, optimistic: nil)
        case variable_kind(name)
        when :ivar then bind_ivar(scope, name, type, optimistic)
        when :cvar then scope.with_cvar(name, type)
        when :global then scope.with_global(name, type)
        else OptimisticOrigin.carry_local_mark(scope, scope.with_local(name, type), name, optimistic)
        end
      end

      # An ivar on its ADR-58 declaration seed reaches {.bind} through {.reflective_unknown_ivars}, and through
      # `ExpressionTyper#prefix_answered_scope`; rebinding it re-stamps the declaration mark, as
      # `ReflectiveIvarWrite.apply` does, so a nil in the seed fuels no nil-receiver diagnostic.
      def bind_ivar(scope, name, type, optimistic)
        bound = OptimisticOrigin.carry_ivar_mark(scope, scope.with_ivar(name, type), name, optimistic)
        scope.declaration_sourced?(:ivar, name) ? bound.seed_declaration_sourced_ivar(name, type) : bound
      end

      # The optimistic nil-freeness mark `scope` holds for a name from {.writes}, or nil.
      def optimistic_mark(scope, name)
        case variable_kind(name)
        when :ivar then scope.optimistic_ivar(name)
        when :local then scope.optimistic_local(name)
        end
      end

      def ivar_name?(name) = variable_kind(name) == :ivar

      def local_name?(name) = variable_kind(name) == :local

      # Ruby spells a global with a leading `$`, a class variable with `@@`, an instance variable with a single
      # `@`, and a local with none of them.
      def variable_kind(name)
        if name.start_with?("$") then :global
        elsif name.start_with?("@@") then :cvar
        elsif name.start_with?("@") then :ivar
        else :local
        end
      end

      # The nodes that change a receiver's CONTENT without rebinding it: a call to a name the straight-line
      # widening responds to ({MutationWidening::SHAPE_MUTATORS}), and the index writes that store through
      # `[]=` without being a `[]=` call ({IndexWriteWidening::CONTENT_WRITE_NODE_CLASSES}, the one list the
      # block-return threading gate and the captured-local write-back read too).
      INDEX_STORE_NODES = IndexWriteWidening::CONTENT_WRITE_NODE_CLASSES
      private_constant :INDEX_STORE_NODES

      # The captured outer locals the body mutates in place, each mapped to its mutation sites (the nodes
      # above) in source order. A site counts through every variable its receiver can evaluate to
      # ({ReceiverAlias.candidates}), at any nesting depth as long as a local's read does not resolve inside a nested
      # block ({.outer_local?}), and a local is excluded on exactly the terms {.writes} excludes it.
      #
      # Under `non_locals: true` the instance variables, class variables and globals the body mutates in place
      # count too, on the terms {.writes} takes a rebound one ({.rebindable_non_local?}). Since the block-return
      # threading gate threads an index write, `@cache[:first] ||= e; @cache[:first] == 2` would otherwise type
      # every position from the empty entry hash, store THAT position's `e`, and fold `find` to `2` where Ruby,
      # keeping the first iteration's `1`, answers `nil`; `$seen << x; n == 1` after `n = $seen.size` folded
      # `find` to `nil` the same way. A class variable or global counts only as the receiver itself (parentheses
      # aside), not through a branch that selects it.
      #
      # A local also counts through the two routes straight-line code widens it by without reading it as the
      # receiver. A mutator on an element read rooted at it (`a[0] << e`, the local {ElementReadWidening}
      # widens) is a site of that local. A self-call whose callee content-mutates the parameter a local is passed
      # to (`add_to(a, e)`, the local `StatementEvaluator#content_mutated_arguments` reports) is a
      # {UnknownStoreWidening::CalleeStore} site of it. Both were invisible here, so every position of the fold
      # read the local at its entry contents: `a = [[1]]; [1, 2].map { |e| v = a[0].size; a[0] << e; v }`
      # folded to `[1, 1]` where Ruby answers `[1, 2]`.
      #
      # @param base_scope — the call-site scope the block closes over.
      # @param non_locals — also collect the instance variables, class variables and globals the body mutates
      #   in place.
      # @return `{ name => [site, ...] }`, empty for the overwhelmingly common body that mutates nothing
      #   captured.
      def content_mutations(block_node, base_scope, non_locals: false, body: block_node.body)
        return NO_SITES if body.nil?

        introduced = nil
        body_mutation_sites(body, base_scope, non_locals) { introduced ||= introduced_locals(block_node) }
      end

      # Issue #1412 — false when `node` certainly holds nothing {.writes} (with `outliving: true`) or
      # {.content_mutations} could collect against `base_scope`: no write to a local it binds, no instance, class or
      # global variable write, no mutator or index store, and no self-call passing a local. It over-approximates
      # (a write a block parameter shadows still answers true) and allocates nothing, so a caller can skip both
      # scans, and whatever it would compute only to use their answers, for the common body that touches no capture.
      def may_touch_capture?(node, base_scope)
        return true if capture_touch?(node, base_scope)

        node.rigor_each_child { |child| return true if may_touch_capture?(child, base_scope) }
        false
      end

      def capture_touch?(node, base_scope)
        klass = node.class
        return base_scope.locals.key?(node.name) if LOCAL_WRITE_NODES.include?(klass)
        return true if NON_LOCAL_WRITE_NODES.include?(klass) || INDEX_STORE_NODES.include?(klass)
        return false unless klass == Prism::CallNode

        receiver = node.receiver
        return true if receiver && MutationWidening::SHAPE_MUTATORS.include?(node.name)

        ReflectiveIvarWrite.self_write?(node) || callee_call?(node)
      end

      # Issue #1412 — {.content_mutations} for a `while` / `until` / `for` body: the locals bound in `base_scope`
      # (the scope the loop body first enters from) that the body mutates in place. A loop body opens no scope and
      # introduces no name, so every such local counts on the same depth terms a block's capture does — a read
      # that resolves inside a nested block or lambda, or inside a nested `def` or class body, is not the loop's.
      #
      # @return `{ name => [site, ...] }`, empty for the common body that mutates nothing.
      def loop_content_mutations(statements, base_scope)
        return NO_SITES if statements.nil?

        body_mutation_sites(statements, base_scope, false) { NO_INTRODUCED }
      end

      NO_INTRODUCED = Set.new.freeze
      private_constant :NO_INTRODUCED

      # The mutation sites under `body` whose reads name a variable {.captured_target?} accepts, keyed by name.
      # The block yields the names the enclosing construct introduces, asked only when a local site is found.
      #
      # A site whose receiver is a body local that aliases a capture (`l2 = log; l2 << e`) mutates that capture's
      # object, so it is attributed to the capture as well ({.aliased_captures}): left out, the next iteration
      # read `log` at its entry `[]` and `[1, 2].inject(0) { |a, e| r = a + log.size; l2 = log; l2 << e; r }`
      # folded to `0` where Ruby answers `1` (issue #1332).
      def body_mutation_sites(body, base_scope, non_locals, &)
        sites = nil
        evaluator = nil
        aliases = nil
        Source::NodeWalker.each_with_ancestors(body) do |descendant, ancestors|
          # A callee is resolved in the call-site scope, as the straight-line callee floor resolves it.
          mutation_sites(descendant) { evaluator ||= StatementEvaluator.new(scope: base_scope) }&.each do |site|
            site_reads(site).each do |read|
              targets = captured_target?(read, ancestors, base_scope, non_locals, &) ? [read] : []
              if read.is_a?(Prism::LocalVariableReadNode)
                aliases ||= local_aliases(body)
                targets.concat(aliased_captures(read.name, aliases, base_scope, non_locals, Set.new, &))
              end
              targets.each { |target| ((sites ||= {})[target.name] ||= []) << site }
            end
          end
        end
        sites || NO_SITES
      end

      # `{ name => [[read, ancestors], ...] }`: every variable read a local write under `body` may store
      # ({ReceiverAlias.candidates} of its value), with the ancestors {.captured_target?} resolves it against.
      def local_aliases(body)
        aliases = {}
        Source::NodeWalker.each_with_ancestors(body) do |node, ancestors|
          next unless node.is_a?(Prism::LocalVariableWriteNode) || node.is_a?(Prism::LocalVariableOrWriteNode)

          ReceiverAlias.candidates(node.value).each do |read|
            (aliases[node.name] ||= []) << [read, ancestors + [node]]
          end
        end
        aliases
      end

      # The captured reads the local `name` may alias, followed through local-to-local copies (`l3 = l2 = log`).
      # It over-approximates — a write in any branch, or in a nested scope reusing the name, counts — which only
      # widens a capture's binding.
      def aliased_captures(name, aliases, base_scope, non_locals, visited, &)
        return [] unless visited.add?(name)

        aliases.fetch(name, NO_NAMES).flat_map do |read, ancestors|
          if captured_target?(read, ancestors, base_scope, non_locals, &)
            [read]
          elsif read.is_a?(Prism::LocalVariableReadNode)
            aliased_captures(read.name, aliases, base_scope, non_locals, visited, &)
          else
            NO_NAMES
          end
        end
      end

      # The mutation site `node` is — the node itself, or a {UnknownStoreWidening::CalleeStore} for a self-call
      # whose callee content-mutates a local it is passed — or nil. A self-call is resolved by the
      # `StatementEvaluator` the block yields, which the caller builds only when one is needed. A mutator name
      # called on `self` (`self.store(h, k)`, `self.push(a, x)`) names no variable as its receiver, so it is asked
      # as a self-call, as the straight-line callee floor asks it.
      def mutation_site(node)
        receiver = mutated_receiver(node)
        return node if receiver && !receiver.is_a?(Prism::SelfNode)
        return nil unless callee_call?(node)

        arguments = yield.content_mutated_arguments(node)
        arguments.empty? ? nil : UnknownStoreWidening::CalleeStore.new(node, arguments, false)
      end

      # {.mutation_site} and, for a self-call that is handed a local as `*a`, `**h` or `&h` (issue #4492), the
      # {UnknownStoreWidening::CalleeStore} of its parts; or nil for neither.
      def mutation_sites(node, &)
        site = mutation_site(node, &)
        return site && [site] unless callee_call?(node)

        parts = yield.part_mutated_arguments(node)
        return site && [site] if parts.empty?

        [site, UnknownStoreWidening::CalleeStore.new(node, parts, true)].compact
      end

      # The variable reads a mutation site reaches: a callee store's arguments, the local an element read is
      # rooted at, or else {ReceiverAlias.mutated_reads} of the receiver.
      def site_reads(site)
        return site.arguments if site.is_a?(UnknownStoreWidening::CalleeStore)

        receiver = mutated_receiver(site)
        path = ElementReadWidening.element_read_path(receiver)
        path ? [path.first] : ReceiverAlias.mutated_reads(receiver)
      end

      # The variable reads `node` itself changes in place, on the terms a block body's sites are read
      # ({.mutation_site}, {.site_reads}), resolved in `base_scope`.
      def mutation_reads(node, base_scope)
        sites = mutation_sites(node) { StatementEvaluator.new(scope: base_scope) }
        sites ? sites.flat_map { |site| site_reads(site) } : NO_NAMES
      end

      # A call to a method on `self` (implicit or explicit) that passes a local it reads ({HandedLocals}) as an argument
      # or a keyword's value — the only kind the callee floor can report a site for, so the only kind worth resolving.
      def callee_call?(node)
        return false unless node.is_a?(Prism::CallNode)
        return false unless node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode)

        block = node.block
        return true if block.is_a?(Prism::BlockArgumentNode) && hands_read_local?(block.expression)

        arguments = node.arguments&.arguments
        !arguments.nil? && arguments.any? { |argument| hands_read_local?(argument) }
      end

      def hands_read_local?(argument)
        if argument.instance_of?(Prism::KeywordHashNode)
          return argument.elements.any? { |pair| hands_read_local?(pair.value) }
        end

        argument = argument.expression if argument.instance_of?(Prism::SplatNode)

        HandedLocals.any?(argument) { |handed| !HandedLocals.write?(handed) }
      end

      # True when `read` names a variable {.content_mutations} collects: a {.content_target?} which, when it is a
      # local, does not resolve inside a nested block and is not one the block introduces (the block yields that set,
      # computed only when needed). An `it` read is never one: it is the parameter of the innermost block around
      # it, so the body's own `it` is introduced and a nested block's `it` is that block's.
      def captured_target?(read, ancestors, base_scope, non_locals)
        return false if read.is_a?(Prism::ItLocalVariableReadNode)
        return false unless content_target?(read, base_scope, non_locals)
        return true unless read.is_a?(Prism::LocalVariableReadNode)

        outer_local?(read, ancestors) && !yield.include?(read.name)
      end

      # A local bound at the call site (the block's own names are excluded by the caller), or — under
      # `non_locals:` — an instance variable, class variable or global {.rebindable_non_local?} accepts.
      def content_target?(read, base_scope, non_locals)
        return base_scope.locals.key?(read.name) if read.is_a?(Prism::LocalVariableReadNode)

        non_locals && rebindable_non_local?(base_scope, read.name)
      end

      # False when a local read or write resolves inside a scope nested between the body and `node`. Prism resolves a
      # name in a nested block's own scope first, so `[[9]].each { |a| a << x }` mutates, and `[[9]].each { |a| a =
      # x }` rebinds, that block's parameter, not the outer local that happens to share its name: its `depth` stops
      # short of the body's own scope. A `def`, `class`, `module` or `class << self` body opens a scope of its own
      # that sees no outer local at all, so `def helper; z = 5; end` writes the method's `z` — but only its body,
      # and a `def`'s parameters, are that scope: a `def (o = x).m` receiver, a `class Foo < (s = x)` superclass or
      # a `class << (t = x)` target runs in the enclosing one and is left to the depth test. {.writes} and
      # {.content_mutations} both ask it, so the two sets cannot disagree about which `a` a site names. A name
      # resolving in the body's own scope is left to the block-introduced exclusion: Prism puts an outer local there
      # only when the parse never saw it declared, which a synthetic call-site scope can still bind.
      def outer_local?(node, ancestors)
        nesting = 0
        ancestors.each_with_index do |ancestor, index|
          return false if hard_scope_entered?(ancestor, ancestors[index + 1] || node)

          nesting += 1 if NESTED_SCOPE_NODES.include?(ancestor.class)
        end
        node.depth >= nesting
      end

      # True when `child`, the next node on the path, is inside the scope `ancestor` opens.
      def hard_scope_entered?(ancestor, child)
        case ancestor
        when Prism::DefNode then child.equal?(ancestor.body) || child.equal?(ancestor.parameters)
        when Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode then child.equal?(ancestor.body)
        else false
        end
      end

      NESTED_SCOPE_NODES = Set[Prism::BlockNode, Prism::LambdaNode].freeze
      private_constant :NESTED_SCOPE_NODES

      # The index arm spells {INDEX_STORE_NODES} out rather than splatting it: `when *ARRAY` copies the array
      # on every evaluation, and this runs once per node of every scanned block body, which cost `rigor check`
      # about 126K allocations over the v0.3.9 `lib` ([#1502](https://github.com/rigortype/rigor/issues/1502),
      # the shape `DeclarationWalk::Rules::META_CONSTANT_WRITE_NODES` records). Keep the arm and the list in step.
      def mutated_receiver(node)
        case node
        when Prism::CallNode then node.receiver if MutationWidening::SHAPE_MUTATORS.include?(node.name)
        when Prism::IndexOrWriteNode, Prism::IndexAndWriteNode, Prism::IndexOperatorWriteNode,
             Prism::IndexTargetNode
          node.receiver
        end
      end

      # Names the block itself introduces: parameters (numbered parameters included, via
      # `BlockParameterBinder`) plus the explicit `;`-prefixed block-locals on `BlockParametersNode`.
      def introduced_locals(block_node)
        introduced = Set.new(BlockParameterBinder.new.bind(block_node).keys)
        params_root = block_node.parameters
        params_root.locals.each { |loc| introduced << loc.name } if params_root.is_a?(Prism::BlockParametersNode)
        introduced
      end
    end
  end
end
