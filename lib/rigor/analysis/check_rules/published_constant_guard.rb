# frozen_string_literal: true

require "prism"

require_relative "../../source/constant_path"
require_relative "../../source/node_children"

module Rigor
  module Analysis
    module CheckRules
      # Issue #644 — the shared "does this expression's constancy rest on a constant declared in ANOTHER
      # file?" predicate, and the single question the truthiness rule family must ask.
      #
      # The cross-file value-constant table publishes `MODE = :production` project-wide so a reader can
      # dispatch on it, type an argument with it, and see `MODE.upcase` fail. That is the precision the table
      # exists for. What it must NOT do is let a rule *conclude* from the value: `if MODE == :production` in
      # another file folds to `Constant[true]`, and reporting that as `flow.always-truthy-condition` fires on
      # correct code — on the single Ruby idiom whose whole point is a project-wide constant that gets
      # branched on, whose declaration the reader's author never opened. A configuration constant read in ten
      # files would put a warning in all ten.
      #
      # This is [ADR-58](../../../../docs/adr/58-ivar-field-typing.md)'s discipline applied to a
      # different carrier: "a consumer may only ever *withhold* a firing it would otherwise make, so the mark
      # can lose precision but can never manufacture a false positive"
      # (`docs/internal-spec/inference-engine.md` § "Carrier and discipline"). The carrier is deliberately NOT
      # the ADR-58 `Set[[kind, name]]`: that set is flow state, keyed on a *binding* that rebinding drops, and
      # it is already shared by two marks with opposite join policies (ADR-67 WD6b's `:inferred_param` unions
      # where ADR-58's kinds intersect). "Which constants did the project publish, and which does this file
      # declare itself" is ambient, never varies along a flow edge, and so belongs in the
      # `Scope::DiscoveryIndex` — which is exactly ADR-53's membership criterion.
      #
      # `rooted?` is purely syntactic, in the shape of {InferredParamGuard}: it walks a predicate expression
      # down to the roots its constancy could rest on and reports whether any is a published foreign
      # constant. It covers
      #
      # - the bare predicate: `if PAGE_SIZE`, `unless AppConfig::LOG_LEVEL`
      # - a comparison or any method chain on one: `MODE == :production`, `PAGE_SIZE > 100`, `VERSION >= 3`
      # - a constant in ARGUMENT position: `%i[development test].include?(ENV_NAME)` — unlike
      #   {InferredParamGuard}, arguments are walked, because a predicate's fold rests on its arguments just
      #   as much as on its receiver
      # - `&&` / `||` / parentheses / `rescue` composition, and `!`, which Prism spells as a `CallNode`
      # - ONE interprocedural hop into a project predicate method whose body reads such a constant, whatever
      #   spells its owner: `unless production?` (implicit self), `self.prod?`, `AppConfig.production?` (the
      #   idiomatic shape — a configuration module exposing predicates), a lexically relative
      #   `Inner.production?`, and a call chain `KlassConfig.new.production?`. The owner comes from the
      #   receiver's inferred TYPE, so every spelling that names the same module lands on the same table. The
      #   hop is bounded (one level, a node budget) and deliberately coarse: ANY published foreign constant
      #   anywhere in the callee's body declines, rather than a proof that the return value derives from it.
      #   Over-declining withholds a warning; under-declining would emit one. ADR-58's *Non-transitivity*
      #   passage is the precedent for stopping at one hop rather than building a provenance channel through
      #   the return memo.
      #
      # - a value COPIED out of such a constant before the predicate reads it (issue #667) — into a local
      #   (`m = AppConfig::MODE; m == :x`), into an ivar (`@mode = AppConfig::MODE` in `initialize`) or a class
      #   variable (`@@mode = AppConfig::MODE` in `def self.setup`, issue #3443), or
      #   through a same-file alias (`MODE2 = AppConfig::MODE`). A copy has no spelling for the root walk to
      #   recognise, so the provenance is stamped on the value where the copy happens and travels with it:
      #   the first two on the `Scope` flow carrier `published_constant_sourced` (dropped by any rebinding,
      #   unioned at a join), the alias on the per-file `published_constant_alias_names` census table, which
      #   needs no flow machinery at all because a constant write is not flow. This walk only READS those
      #   marks — the widening ADR-58's *Non-transitivity* passage forbids is inferring one AT a consumer,
      #   and the establishing transitions are named in
      #   `docs/internal-spec/inference-engine.md` § "The truthiness withholding".
      #
      # Deliberately NOT covered: two interprocedural hops (`live? -> prod? -> MODE`).
      module PublishedConstantGuard
        # A defensive depth cap against a pathological chain (the walk is otherwise linear in chain length).
        MAX_DEPTH = 64

        # A node cap on the one-hop callee-body scan, so a predicate calling a very large method cannot make
        # rule collection quadratic. Exhausting it answers false — the firing direction, and the same
        # conservative default the collector's other gates take when they cannot decide.
        BODY_SCAN_BUDGET = 2000

        module_function

        # @return true when the rule MUST withhold its firing.
        def rooted?(node, scope, depth = 0)
          return false if node.nil? || depth > MAX_DEPTH || scope.nil?

          case node
          when Prism::ConstantReadNode, Prism::ConstantPathNode then published_constant_node?(node, scope)
          when Prism::LocalVariableReadNode then scope.published_constant_sourced?(:local, node.name)
          when Prism::InstanceVariableReadNode then scope.published_constant_sourced?(:ivar, node.name)
          when Prism::ClassVariableReadNode then scope.published_constant_sourced?(:cvar, node.name)
          when Prism::CallNode then rooted_call?(node, scope, depth)
          else rooted_through_composition?(node, scope, depth)
          end
        end

        # `&&` / `||` / `rescue` combine two operands and a parenthesised or multi-statement body yields its
        # last: the produced value is constant only if a rooted operand made it so, so declining on either
        # side is the withholding direction.
        def rooted_through_composition?(node, scope, depth)
          case node
          when Prism::AndNode, Prism::OrNode
            rooted?(node.left, scope, depth + 1) || rooted?(node.right, scope, depth + 1)
          when Prism::RescueModifierNode
            rooted?(node.expression, scope, depth + 1) || rooted?(node.rescue_expression, scope, depth + 1)
          when Prism::ParenthesesNode then rooted?(last_statement(node.body), scope, depth + 1)
          when Prism::StatementsNode then rooted?(node.body.last, scope, depth + 1)
          else false
          end
        end

        # A call is rooted when its receiver is, when any argument is, or when the project method it names
        # reads such a constant (the one interprocedural hop).
        def rooted_call?(node, scope, depth)
          return true if rooted?(node.receiver, scope, depth + 1)
          return true if Array(node.arguments&.arguments).any? { |arg| rooted?(arg, scope, depth + 1) }

          callee_reads_published_constant?(node, scope)
        end

        # The one hop. Resolves the callee through the ordinary `Scope` accessors (so the ADR-46 recorder sees
        # the read and the caller gains an edge to the callee — the conservative direction) and scans its
        # body. Fails soft to false: a resolution this cannot make is not a reason to withhold.
        #
        # Issue #3199 — the empty-table shortcut is taken only when no ADR-46 recorder is watching: the scan's
        # `Scope#published_constant?` questions are what record the `constant:` edges, and a reader that skipped
        # them would not be re-checked when another file publishes a constant the callee's body names.
        def callee_reads_published_constant?(node, scope)
          return false if scope.published_constant_names.empty? && !Analysis::DependencyRecorder.recording?

          def_node, body_self = resolve_callee(node, scope)
          return false if def_node.nil?

          body_reads_published_constant?(def_node.body, callee_body_scope(def_node, body_self, scope))
        rescue StandardError
          false
        end

        # Issue #3437 — the scope the callee's body is asked under. `Scope#published_constant?` matches a file's
        # own constant by the names a reference can resolve to WHERE IT IS WRITTEN, and the body's constants are
        # written in the callee, not at the call: `AppConfig.production?` called from the top level reads `MODE`
        # inside `module AppConfig`. So the scope carries the `Module.nesting` the declaration walk recorded for
        # the def and the owner the call resolved it on, which are what `ExpressionTyper` types the same body
        # under. An unrecorded nesting stays nil, and the reader peels the owner's name as it does there. A
        # top-level def's `body_self` is nil and its unrecorded nesting is the top level's empty one, so no class
        # the CALL sits in lends the body a namespace.
        def callee_body_scope(def_node, body_self, scope)
          nesting = scope.discovery.recorded_def_nesting(def_node)
          nesting ||= [] if body_self.nil?
          scope.with_self_type(body_self).with_lexical_nesting(nesting)
        end

        # `foo` / `self.foo` resolve against the enclosing self. Every other receiver resolves through its
        # inferred TYPE, never through the name it was spelled with: `Inner.production?` inside `module Outer`
        # is `Outer::Inner`, and keying the table on the bare `Inner` both misses that (a new warning on
        # ordinary code) and, where a top-level `Inner` also exists, reads the WRONG module's methods. That is
        # the defect family #635 fixed in `Narrowing`, so the engine's own resolver answers it rather than a
        # walk reimplemented here. Going through the type also covers a call-chain receiver for free —
        # `KlassConfig.new.production?` types `Nominal[KlassConfig]`, whose instance table is the one to read.
        #
        # Answers `[def_node, body_self]`: the def and the `self` its body runs with, which is the receiver's type
        # for a typed receiver, the owner the def was found on for an implicit self, and nil for a top-level def.
        def resolve_callee(node, scope)
          receiver = node.receiver
          return resolve_self_call(node.name, scope) if receiver.nil? || receiver.is_a?(Prism::SelfNode)

          receiver_type = scope.type_of(receiver)
          [resolve_typed_receiver_call(receiver_type, node.name, scope), receiver_type]
        end

        # A `Singleton[X]` receiver names the singleton table (`AppConfig.production?`, a module's own
        # predicates); a `Nominal[X]` receiver names the instance one. Anything else — `Dynamic`, a constant
        # that resolves to no project class — is not a hop this walk can make.
        def resolve_typed_receiver_call(receiver_type, method_name, scope)
          case receiver_type
          when Type::Singleton then scope.singleton_def_for(receiver_type.class_name, method_name)
          when Type::Nominal then scope.user_def_for(receiver_type.class_name, method_name)
          end
        end

        # A `Singleton[X]` self (a `def self.…` body) names the singleton chain: the class's own `def self.`s, the
        # modules it `extend`s, then its superclass's singleton side. A `Nominal[X]` self names the instance chain:
        # the class's own defs, then its project ancestors' (an `include`d helper, a superclass's predicate). An
        # ancestor-found body runs with the class that defines it as `self`. No class at all is the top-level
        # pseudo-class.
        #
        # Issue #3437 review — a chain that misses falls back to the top-level table, and only then: Ruby finds the
        # class's own or an ancestor's method first, so a def there shadows a top-level one of the same name. A
        # top-level def is a private `Object` method, so an implicit-self call reaches it from any class body;
        # before the ivar census asked under the class's scope, its implicit-self hop resolved at the top level and
        # found it, and a lookup that stopped at the class lost that withholding.
        def resolve_self_call(method_name, scope)
          self_type = scope.self_type
          owner = self_type.respond_to?(:class_name) ? self_type.class_name : nil
          found = owner.nil? ? nil : resolve_class_self_call(self_type, owner, method_name, scope)
          found || [scope.top_level_def_for(method_name), nil]
        end

        def resolve_class_self_call(self_type, owner, method_name, scope)
          singleton = self_type.is_a?(Type::Singleton)
          def_node, definer =
            if singleton
              scope.singleton_def_through_ancestors(owner, method_name)
            else
              scope.user_def_through_ancestors(owner, method_name)
            end
          return nil if def_node.nil?
          return [def_node, self_type] if definer == owner

          [def_node, definer_self_type(definer, singleton)]
        end

        # The `self` an ancestor-found body is asked with. Only its class name reaches the question
        # ({Scope#published_constant?} reads that name's `Module.nesting` fallback and `:constants` chain), so a
        # singleton chain's definer (a superclass's `def self.`, a module the class `extend`s) is named by its own
        # name on the side the chain was walked.
        def definer_self_type(definer, singleton)
          singleton ? Type::Combinator.singleton_of(definer) : Type::Combinator.nominal_of(definer)
        end

        def body_reads_published_constant?(root, scope)
          scan_body(root) { |node| return true if published_constant_node?(node, scope) }
          false
        end

        # Issue #3186 — the constant spellings the one hop's body scan would ask `Scope#published_constant?` about,
        # sorted and de-duplicated: every node {#body_reads_published_constant?} visits within its budget, in its
        # order. A reference written with a leading `::` keeps it here (`::MODE`), because the question differs:
        # it names the top level alone (issue #3437). The ADR-89 WD2 gate stores the list beside a def's return
        # summary and compares it on an edit: a reader the gate skips would otherwise keep a withholding (or a
        # firing) the edited body no longer earns. The hop's answer also turns on the `Module.nesting` the def is
        # written under ({#callee_body_scope}), which no edit of the def's own text moves.
        def body_constant_spellings(root)
          spellings = []
          scan_body(root) do |node|
            spelling = constant_spelling(node)
            next if spelling.nil?

            spellings << (Source::ConstantPath.rooted?(node) ? "::#{spelling}" : spelling)
          end
          spellings.uniq.sort
        end

        # Yields each node of `root` the hop's scan visits, stopping once {BODY_SCAN_BUDGET} is spent. An explicit
        # worklist rather than recursion, so the node budget is one loop-carried local instead of a shared mutable
        # cell (the engine value-pins a one-element Array counter and then self-flags the guard's own `negative?`
        # as an always-falsey condition — this rule's own medicine).
        def scan_body(root)
          stack = [root]
          budget = BODY_SCAN_BUDGET
          until stack.empty?
            node = stack.pop
            next unless node.is_a?(Prism::Node)

            budget -= 1
            return if budget.negative?

            yield node
            node.rigor_each_child { |child| stack << child }
          end
        end

        # The reference AS WRITTEN (`AppConfig::MODE`), so `Scope#published_constant?` can match its local
        # exemption on the names that spelling resolves to rather than on the last segment, with the leading
        # `::` beside it: a rooted reference names the top level alone (issue #3437).
        def published_constant_node?(node, scope)
          spelling = constant_spelling(node)
          !spelling.nil? && scope.published_constant?(spelling, rooted: Source::ConstantPath.rooted?(node))
        end

        # The name a constant reference asks the publication tables about, un-rooted, or nil for any other node
        # and for a path that renders no name. A path that renders no qualified name (`self::MODE`) falls back
        # to its own last segment, which is all there is to ask about.
        def constant_spelling(node)
          case node
          when Prism::ConstantReadNode then node.name.to_s
          when Prism::ConstantPathNode then Source::ConstantPath.qualified_name_or_nil(node) || node.name&.to_s
          end
        end

        def last_statement(body)
          body.is_a?(Prism::StatementsNode) ? body.body.last : body
        end
      end
    end
  end
end
