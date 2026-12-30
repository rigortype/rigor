# frozen_string_literal: true

require_relative "../analysis/carrying_cache"
require_relative "../analysis/dependency_recorder"
require_relative "../memo_audit"
require_relative "../typing_state"
require_relative "object_mixins"

module Rigor
  module Inference
    # ADR-140 WD1 (#3790, slice S2) — what the project's source may add to a class RBS declares: the reader
    # {MethodDispatcher::ParamOverlap::Context} documents, asked before an interface parameter is proven not to take an
    # argument. {#call} answers true when the source could make instances of `name`, or of a class it declares below
    # `name`, answer `member`, and true when it cannot tell.
    #
    # - A method the project names `member` anywhere answers for every class: a `def` on any side, an `attr_*`, an
    #   `alias`, a `define_method`, a delegator macro or a refinement ({Scope#project_method_name?}). Which class it
    #   lands on is not asked, so no placement the tables get wrong can withhold it.
    # - Otherwise only a surface the tables cannot enumerate may answer it: a `method_missing`, a mixin neither RBS nor
    #   the project declares, a hook-capable module, a `class_eval`, a macro with computed names. Those are read on the
    #   project chain of `name` and of every project class below it, a class whose superclass the tables do not know
    #   among them unless its superclass is a constructor call that cannot answer `name` (`Struct.new(:a)`, #1979). A
    #   module has no class below it, and the oracle asks the argument's own class too.
    #
    # Not read, where the member is named nowhere else:
    # - what one object's singleton gains (`s.extend(M)` with an `M` nothing declares);
    # - a subclass whose superclass is written through a constant alias (`S = String; class X < S`);
    # - a string `eval` or `class_eval` in a class body (`class Integer; eval(source); end`);
    # - a mixin through a receiver the tables cannot name (`[String].each { |c| c.include(M) }`);
    # - the fields of a constructor call that are computed (`Struct.new(*NAMES)`);
    # - a top-level `include` whose argument is no constant (`include m`, `include(*MODS)`);
    # - the body a `Struct.new(:a) { ... }` block gives, or a reopened constant-assigned Struct (`S = Struct.new(:a)`
    #   then `class S` or `S.class_eval`), where a `method_missing`, an undeclared mixin or a computed name sits.
    #
    # ADR-46 — each question files what its answer read whichever way it went: `defines:<member>`, the class and `mark:`
    # edges of each class asked, and the `subclass_of:` edges of the walk. A question is answered once a run, in a
    # carrying cache (ADR-134 WD5), so a later asker files the same edges without the walk.
    class SourceDefiners
      # Every object is an instance of one of these, so a class below one is no reason for an argument of another class.
      ROOTS = %w[Object Kernel BasicObject].freeze
      # ADR-129 WD1 — a run-scoped Memo keyed on the run-generation token and the environment, whose tables every
      # answer reads and which are fixed for a run.
      MEMO = TypingState.memo(
        :source_definers,
        run_scoped: true, audit: "source definers",
        reason: "answers keyed on the run-generation token and environment identities"
      )
      private_constant :ROOTS, :MEMO

      # @param scope — the call site's scope, or nil
      # @return the reader, or nil with no scope, which proves nothing
      def self.reader(scope) = scope && new(scope)

      def initialize(scope)
        @scope = scope
        freeze
      end

      def call(name, member)
        by_member = (memo[name] ||= {})
        Analysis::CarryingCache.fetch(by_member, member, "source definers", name) { may_define?(name, member) }
      end

      # Whether the project's source declares a class or module `name`. The existence edge is filed whichever way it
      # answers, so a later file that declares it re-checks the asker (ADR-46).
      def declares?(name)
        Analysis::DependencyRecorder.read_last_segment(:class, name) if Analysis::DependencyRecorder.active?
        @scope.discovered_classes.key?(name) || @scope.known_user_class?(name)
      end

      private

      # One thread-local slot, replaced by a new run's ({RefinedDispatch::ConstructedClass}'s shape). Where no runner
      # seeded a token the scope's own discovery index is the key.
      def memo
        return {} if MemoAudit.enabled? && MemoAudit.suspended?

        state = TypingState.current
        slot = state[MEMO]
        generation = @scope.run_generation || @scope.discovery
        environment = @scope.environment
        unless slot && slot[0].equal?(generation) && slot[1].equal?(environment)
          slot = [generation, environment, {}]
          state[MEMO] = slot
        end
        slot[2]
      end

      def may_define?(name, member)
        return true if @scope.project_method_name?(member)
        return true if open_surface?(name, member)
        return object_mixin?(member) if name == ObjectMixins::OWNER
        return false if ROOTS.include?(name) || @scope.environment&.rbs_module?(name)

        RefinedDispatch::OwnMethod.each_subclass(@scope, name, possible_only: true) do |subclass|
          return true if open_surface?(subclass, member)
        end
        false
      end

      # A top-level `include M` is `Object.include(M)`, filed under its own key: its modules are asked what those of
      # `class Object; include M; end` are. `ObjectMixins.answer` is kept as a guard: the open
      # surfaces of `Object` and of the key already give each answer of it that was measured, a chain cut at its walk
      # budget among them, because `chain_answers?` reads a cut chain as one that may answer.
      def object_mixin?(member)
        !ObjectMixins.answer(@scope, member).nil? || open_surface?(ObjectMixins::TOPLEVEL_INCLUDE_KEY, member)
      end

      def open_surface?(name, member)
        envelopes = @scope.parameter_envelopes_of(name)
        Analysis::DependencyRecorder.read_last_segment(:class, name) if Analysis::DependencyRecorder.active?
        return true if Scope::DiscoveryIndex.rewritten_surface?(envelopes)
        return true if ObjectMixins.macro_named?(@scope, name, member)
        # Cost only: a class the project neither declares nor reopens has no project chain to walk.
        return false if envelopes.empty? && !@scope.known_user_class?(name)

        Scope::DiscoveryIndex.open_names_on_chain?(@scope, name, :instance) ||
          surface.chain_answers?(@scope, name, member, open_mixins: true)
      end

      def surface
        require_relative "../analysis/check_rules/rbs_receiver_surface"
        Analysis::CheckRules::RbsReceiverSurface
      end
    end
  end
end
