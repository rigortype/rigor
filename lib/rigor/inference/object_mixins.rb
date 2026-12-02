# frozen_string_literal: true

require_relative "../reflection"
require_relative "../analysis/dependency_recorder"

module Rigor
  module Inference
    # Issue #1697 — the modules the project mixes into `Object`, and what they say about a method name.
    #
    # A top-level `include M` is `main.include`, which is `Object.include`, so M's instance methods exist on
    # every object: bare top-level calls (`main` is an `Object`) and calls on any receiver whose class
    # descends from `Object`. `ScopeIndexer` records that statement under its own owner key
    # ({TOPLEVEL_INCLUDE_KEY}), and an `include M` inside `class Object ... end` on `Object`. The RBS
    # environment knows nothing of either: `Object`'s RBS ancestry is core's, so a direct lookup on an
    # RBS-known receiver misses every one of M's methods. This module is the one place that asks the
    # project's `Object` edges instead, for the
    # `call.unresolved-toplevel` and `call.undefined-method` silences in `Analysis::CheckRules`. Nothing
    # types a call through these edges yet: what Ruby reaches first, even for a bare top-level call, depends
    # on more than the chain shows (a block that rebinds `self`, an `extend` or a singleton `def` on `main`),
    # so typing is issue #1715's.
    #
    # The edges are read through `Scope::ResolutionChain`, the two owners' instance chains, whose search
    # files the ADR-46 class edge of every project entry it passes, the declaring files among them (a file
    # that wrote a top-level `include` is one), so a consumer re-checks when the include that answered for
    # it is edited away. A project that never reopens `Object` and writes no top-level `include` returns
    # before reading anything. The question is a union over the chain, not "which definer does Ruby call":
    # any entry that may define the name answers, so the chain's `settle` verdict is not asked.
    module ObjectMixins
      OWNER = "Object"
      # The owner key `ScopeIndexer` files a top-level `include` under, beside `Object`'s own key, so that
      # no ancestry walk that types a call reaches it (see `ScopeIndexer::MixinTables.toplevel_include_owner`).
      TOPLEVEL_INCLUDE_KEY = "<toplevel-include>"

      module_function

      # How the project's `Object` mixins answer `method_name`, nearest edge first:
      #
      # - `[:rbs, module_name, definition]` — an RBS-declared module declares it; `definition` is its
      #   `RBS::Definition::Method`. `:private_rbs` is the same for a private declaration, which a bare call
      #   reaches and a call with a receiver does not.
      # - `[:source, module_name]` — a project module (or `Object` itself) defines it.
      # - `[:singleton_function, module_name]` — an RBS-declared module declares it only as a singleton method.
      #   Core declares `Math`'s functions that way (`def self.sqrt`) although they are `module_function`s,
      #   whose private instance copies a bare call reaches after `include Math`. RBS cannot tell such a
      #   function from a plain `def self.`, so the answer silences a bare call only.
      # - `[:opaque, module_name]` — a module neither RBS nor the project declares. Its surface cannot be
      #   enumerated, so it may define the name.
      # - `[:truncated, "Object"]` — the chain was cut at its budget with no answer before the cut: a definer
      #   may sit past it, which is uncertainty, not absence.
      # - `nil` — no edge, or every edge names a module known not to declare it.
      #
      # `skip:` names the kinds a caller cannot use; an entry of one of them is passed over and the search
      # goes on to the next, so the answer is a union over the chain for those callers rather than the
      # nearest entry only.
      def answer(scope, method_name, skip: NO_SKIP)
        return nil if scope.nil?

        # ADR-46 — the answer depends on whether a top-level `include` exists anywhere, so a consumer checked
        # while none did must re-check when one appears. The key appears as a declared "class" of the file that
        # writes it (`discovered_class_sources`), which is what this name-keyed existence edge listens for.
        if Analysis::DependencyRecorder.active?
          Analysis::DependencyRecorder.read_last_segment(:class, TOPLEVEL_INCLUDE_KEY)
        end
        EDGE_OWNERS.each do |owner|
          next unless scope.known_user_class?(owner)

          found = answer_on_chain(scope, owner, method_name, skip)
          return found if found
        end
        nil
      end

      # Where `Object`'s project edges are recorded: a top-level `include` under the indexer's own key, and
      # `Object` itself for `include M` in `class Object` (and `Object`'s own definitions).
      EDGE_OWNERS = [TOPLEVEL_INCLUDE_KEY, OWNER].freeze
      private_constant :EDGE_OWNERS

      def answer_on_chain(scope, owner, method_name, skip)
        chain = Scope::ResolutionChain.for(scope, owner, :instance, :methods)
        found = chain.search(scope, side: :instance) do |entry|
          entry_answer = answer_for_entry(scope, entry, method_name)
          entry_answer unless entry_answer.nil? || skip.include?(entry_answer.first)
        end
        return found if found

        chain.truncated? ? [:truncated, owner] : nil
      end
      private_class_method :answer_on_chain

      NO_SKIP = [].freeze
      # An explicit receiver reaches neither a private method (a `module_function`'s instance copy among
      # them) nor, on #746's
      # reading of an ancestor's unknown include (the receiver's own includes only), a module whose surface
      # is unknown: one top-level `include` of an undeclared module would otherwise silence
      # `call.undefined-method` on every receiver in the project.
      EXPLICIT_RECEIVER_SKIP = %i[private_rbs singleton_function opaque].freeze
      private_constant :NO_SKIP, :EXPLICIT_RECEIVER_SKIP

      # Whether some `Object` mixin may define `method_name`: the question the silences ask. A bare
      # top-level call (`receiver: :implicit`, `call.unresolved-toplevel`) counts every answer, an unknown
      # module's included: such an include is the likeliest source of a bare name, and silencing a typo
      # there is the cheaper error. A call with a receiver (`receiver: :explicit`, `call.undefined-method`)
      # counts only a declared, public definition.
      def may_define?(scope, method_name, receiver:)
        skip = receiver == :explicit ? EXPLICIT_RECEIVER_SKIP : NO_SKIP
        !answer(scope, method_name, skip: skip).nil?
      end

      # Whether a receiver of `class_name` reaches `Object`'s mixins at all: `Object` itself, or an RBS
      # class the environment orders below it. A `BasicObject` subclass does not; a class the environment
      # cannot order is not claimed.
      def reaches_object?(scope, class_name)
        name = class_name.to_s.delete_prefix("::")
        return true if name == OWNER

        environment = scope&.environment
        !environment.nil? && environment.class_ordering(name, OWNER) == :subclass
      end

      # A project entry (`Object` itself, or a project module mixed into it) answers when it defines the name;
      # an external one when RBS declares the name on one of the names its spelling can denote (as an instance
      # method, or as a module's singleton function), and is opaque when none of those names is declared at
      # all.
      def answer_for_entry(scope, entry, method_name)
        unless entry.external?
          defines = source_defines?(scope, entry.name, method_name) || macro_named?(scope, entry.name, method_name)
          return defines ? [:source, entry.name] : nil
        end

        # Issue #2094 — a project module with no `def` is held as an external; a macro of its body may name it.
        named = entry.candidates.find { |candidate| macro_named?(scope, candidate, method_name) }
        return [:source, named] if named

        entry.candidates.each do |candidate|
          definition = Rigor::Reflection.instance_method_definition(candidate, method_name, scope: scope)
          return [private_definition?(definition) ? :private_rbs : :rbs, candidate, definition] if definition
          return [:singleton_function, candidate] if singleton_function?(scope, candidate, method_name)
        end
        return nil if entry.candidates.any? { |candidate| declared?(scope, candidate) }

        [:opaque, entry.raw.to_s]
      end
      private_class_method :answer_for_entry

      # Issue #2094 — whether a class-body macro of `owner` was handed `method_name` as a literal
      # (`dsl_method :xdyn`, `def_delegators :@target, :xdyn`). The indexer files every such name as an opaque
      # envelope, since what the macro defines under it is unknown, so the module may define the name.
      def macro_named?(scope, owner, method_name)
        scope.parameter_envelopes_of(owner).key?([:instance, method_name.to_sym])
      end

      def private_definition?(definition)
        definition.respond_to?(:accessibility) && definition.accessibility == :private
      end
      private_class_method :private_definition?

      def singleton_function?(scope, name, method_name)
        environment = scope.environment
        return false if environment.nil? || !environment.rbs_module?(name)

        definition = Rigor::Reflection.singleton_method_definition(name, method_name, scope: scope)
        # Declared on the module itself: its singleton class also answers every `Module` method
        # (`include`, `name`), which no `include` of it brings to the top level.
        !definition.nil? && definition.defined_in.to_s.delete_prefix("::") == name
      end
      private_class_method :singleton_function?

      # Asked of both tables a project method lands in, as `RbsDispatch::MethodLookup.source_declares_through_ancestors?`
      # does: `discovered_methods` withholds a plain `def` written in another file, which is exactly where a
      # top-level `include` usually finds its module. The chain already expands each module's own ancestry, so
      # one entry's own tables are asked.
      def source_defines?(scope, name, method_name)
        scope.discovered_method?(name, method_name, :instance) || !scope.user_def_for(name, method_name).nil?
      end
      private_class_method :source_defines?

      # The same "is this mixin's surface enumerable" reading `UndefinedMethod.known_mixin?` gives a
      # class's own includes (#746): a project class or module, or an RBS declaration Rigor did not
      # synthesize to keep a broken signature buildable.
      def declared?(scope, name)
        return true if scope.discovered_classes.key?(name)
        return false unless Rigor::Reflection.rbs_class_known?(name, scope: scope)

        loader = scope.environment&.rbs_loader
        return true if loader.nil? || !loader.respond_to?(:synthesized_type_names)

        !loader.synthesized_type_names.include?(name)
      end
      private_class_method :declared?
    end
  end
end
