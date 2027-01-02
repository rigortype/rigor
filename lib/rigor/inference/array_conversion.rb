# frozen_string_literal: true

require_relative "../reflection"
# The tier, not `rbs_dispatch/method_lookup` alone: a binder that requires this file first (`multi_target_binder.rb`)
# then loads the tier where it did before the move, so `TypingState.slots` keeps its order on every load path
# (ADR-116 WD14 I9). Requiring the lookup alone declares its memos ahead of `InterfaceShape`'s and `Acceptance`'s slots.
require_relative "method_dispatcher/rbs_dispatch"

module Rigor
  module Inference
    # ADR-116 WD14 (#3487, slice M3) — whether a value provably has no implicit array conversion
    # ({.array_conversion_free?}), the question multiple assignment, a `for` index and pattern binding ask before
    # they split a value as one non-array element. Moved out of the RBS tier, which never asked it, so a binder
    # requires and names this module, not the tier (which this file still loads, above). It reads
    # {MethodDispatcher::RbsDispatch::MethodLookup} for the RBS ancestry and names nothing else of the tier.
    module ArrayConversion
      # Issue #1094 — the methods through which a value can answer Ruby's implicit `to_ary` conversion.
      # Multiple assignment and block auto-splat convert through `rb_check_array_type`, which calls
      # `to_ary` when defined and otherwise asks `respond_to_missing?`, dispatching to `method_missing`
      # when that answers true — so a `Delegator` destructures its target without defining `to_ary`.
      ARRAY_CONVERSION_HOOKS = %i[to_ary method_missing respond_to_missing?].freeze

      # Issue #4544 — what `Kernel#Array` asks for: the implicit conversion, and then an explicit `to_a`.
      KERNEL_ARRAY_HOOKS = [*ARRAY_CONVERSION_HOOKS, :to_a].freeze

      # The hooks every object has a default of.
      DEFAULTED_HOOKS = %i[method_missing respond_to_missing?].freeze

      # The owners whose declarations of those hooks are the defaults rather than an override:
      # `BasicObject#method_missing` raises and `Kernel#respond_to_missing?` answers false.
      ARRAY_CONVERSION_DEFAULT_OWNERS = %w[::BasicObject ::Object ::Kernel].freeze

      # Core value classes whose instances never convert — the answer with no RBS environment to hand.
      ARRAY_CONVERSION_FREE_CORE_CLASSES = %w[
        Integer Float Symbol String Hash Range Regexp Proc NilClass TrueClass FalseClass
      ].freeze

      # The classes `Array` itself inherits from. A `Nominal[Object]` is routinely an array at runtime, so
      # the RBS walk below, which reads the named class's own ancestry, cannot vouch for them.
      ARRAY_SUPERCLASSES = %w[Object BasicObject].freeze

      class << self
        # Issue #1094 — whether an instance of `class_name` provably has no implicit array conversion, so
        # `a, b = value` binds `a` to the value and `b` to `nil` rather than splatting it. Shares ADR-43's
        # rationale for when an RBS ancestry is closed: the RBS of a class the environment KNOWS is the method
        # set every other negative rule already trusts (`call.undefined-method` fires on it), while a class the
        # environment does not know — a Ruby-source class, whatever it inherits — is an open hierarchy and
        # declines, exactly as ADR-43 keeps it on the Dynamic fallback. Modules and `Array`'s own superclasses
        # decline because a value of those types is routinely something else. A project `def` of any hook on
        # the class, its source ancestors, or the default owners declines too: the project's source outranks
        # the RBS it did not write. Without a `scope` only the core list answers.
        #
        # Issue #4544 — `to_a:` widens the question for `Kernel#Array`, which also calls `to_a`, and needs a `scope`:
        #
        # - `:redefined` — no project `def` of `to_a` either. An RBS `to_a` passes, so what it declares stands.
        # - `:any` — no `to_a` from anywhere. Here a project class can pass: `Array(v)` is `[v]` for most of them, so
        #   its source ancestry is walked ({.source_ancestry_free?}) where the other two questions decline.
        def array_conversion_free?(class_name, scope, to_a: nil)
          name = class_name.to_s.delete_prefix("::")
          return kernel_array_free?(name, scope) if to_a == :any
          return false if to_a ? project_converts?(name, scope) : project_defines_array_conversion?(name, scope)
          return true if ARRAY_CONVERSION_FREE_CORE_CLASSES.include?(name)
          return false if scope.nil? || ARRAY_SUPERCLASSES.include?(name)

          rbs_ancestry_array_conversion_free?(name, scope.environment)
        end

        private

        # {.project_defines_array_conversion?} with `to_a`, and with the `def`s other files write, which the existence
        # table that one reads leaves out. Each owner is asked through its own source ancestry, whose miss files the
        # edges a later definition on it fires (ADR-46); a definition on any other class fires none of them.
        def project_converts?(name, scope)
          owners = [name, *owners_beside(name, scope)].uniq
          KERNEL_ARRAY_HOOKS.any? { |hook| owners.any? { |owner| project_def?(owner, hook, scope) } } ||
            project_defines_array_conversion?(name, scope, KERNEL_ARRAY_HOOKS)
        end

        def project_def?(owner, hook, scope)
          !scope.user_def_through_ancestors(owner, hook).first.nil? ||
            scope.discovered_method_through_ancestors?(owner, hook, :instance)
        end

        # The RBS ancestors of `name` and the default owners, whose reopening reaches the instance.
        def owners_beside(name, scope)
          [*MethodDispatcher::RbsDispatch::MethodLookup.rbs_instance_ancestor_names(name, scope.environment),
           *ARRAY_CONVERSION_DEFAULT_OWNERS.map { |owner| owner.delete_prefix("::") }]
        end

        def kernel_array_free?(name, scope)
          return false if ARRAY_SUPERCLASSES.include?(name) || scope.discovery.declared_module?(name)
          return false if scope.environment&.rbs_module?(name)
          return false if project_converts?(name, scope)

          # A class RBS does not declare still inherits what a signature gives every object.
          declared = [name, "Object"].find { |owner| Rigor::Reflection.rbs_class_known?(owner, environment: scope.environment) }
          return false if declared && rbs_converts?(declared, scope.environment)

          source_ancestry_free?(name, scope)
        end

        # Whether the ancestry the project's source gives `name` is known to its end and nothing RBS declares on it
        # converts. The `def`s on it are {.project_converts?}'s, which walks the same chain first and files the classes
        # read and the names missed on it (ADR-46).
        def source_ancestry_free?(name, scope)
          chain = Scope::ResolutionChain.for(scope, name, :instance, :methods)
          !open_ancestry?(chain, scope) &&
            chain.entries.all? { |entry| !entry.external? || external_free?(entry, scope) }
        end

        # Whether the chain may hold an ancestor it does not list: it ends in a superclass no table names,
        # or a mixin may add a module to it. A `Data.define` superclass is not in the tables but is known: `Data` has
        # no conversion.
        def open_ancestry?(chain, scope)
          return true if chain.wildcard_mixin?
          return true if chain.opaque_tail?(scope) && scope.data_member_layout(chain.level_classes.last).nil?

          KERNEL_ARRAY_HOOKS.any? { |hook| Scope::ResolutionChain::ClassMixed.open?(scope, chain, hook) }
        end

        # An ancestor the chain does not walk: one RBS declares, or a project class or module with an empty body.
        def external_free?(entry, scope)
          environment = scope.environment
          known = entry.candidates.find { |name| Rigor::Reflection.rbs_class_known?(name, environment: environment) }
          return !entry.declared_name(scope).nil? if known.nil?

          !project_converts?(known, scope) && !rbs_converts?(known, environment)
        end

        # Whether RBS gives `name` a conversion. `BasicObject` and `Kernel` declare the other two hooks by default, but
        # no default owner declares `to_ary` or `to_a`, so a signature that does gives every object one.
        def rbs_converts?(name, environment)
          definition = Rigor::Reflection.instance_definition(name, environment: environment)
          return true if definition.nil?

          KERNEL_ARRAY_HOOKS.any? do |hook|
            method = definition.methods[hook]
            method && !(DEFAULTED_HOOKS.include?(hook) && default_owner?(method))
          end
        end

        # ADR-17's boundary for what the project's source can add to a class: a `def` in the analysed file
        # (`Scope#discovered_method*`, walked through the source ancestry) or in a `pre_eval:` file
        # (`Environment#project_patched_methods`). Both are asked about the class, its RBS ancestors and the
        # default owners, because a hook added to any of them reaches the instance.
        def project_defines_array_conversion?(name, scope, hooks = ARRAY_CONVERSION_HOOKS)
          return false if scope.nil?

          owners = [name, *owners_beside(name, scope)].uniq
          patched = scope.environment&.project_patched_methods
          patched = nil if patched && patched.empty?
          hooks.any? do |hook|
            scope.discovered_method_through_ancestors?(name, hook, :instance) ||
              owners.any? do |owner|
                scope.discovered_method?(owner, hook, :instance) ||
                  !patched&.lookup(class_name: owner, method_name: hook, kind: :instance).nil?
              end
          end
        end

        def rbs_ancestry_array_conversion_free?(name, environment)
          return false if environment.nil?
          return false unless Rigor::Reflection.rbs_class_known?(name, environment: environment)
          return false if environment.rbs_module?(name)

          definition = Rigor::Reflection.instance_definition(name, environment: environment)
          !definition.nil? && !overridden_hook?(definition)
        end

        # Whether an owner other than the default ones declares an implicit hook.
        def overridden_hook?(definition)
          ARRAY_CONVERSION_HOOKS.any? do |hook|
            method = definition.methods[hook]
            method && !default_owner?(method)
          end
        end

        def default_owner?(method) = ARRAY_CONVERSION_DEFAULT_OWNERS.include?(method.defined_in.to_s)
      end
    end
  end
end
