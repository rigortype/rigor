# frozen_string_literal: true

module Rigor
  class Scope
    class ResolutionChain
      # #3895 — {ClassMixed}'s narrower read of an `extend ActiveSupport::Concern` module ({.every_kind?}): its own DSL
      # statements and its inert calls ({INERT_CALL}) do not make it answer every name, unless the project may have
      # changed what the concern DSL does ({.concern_patched?}).
      module ClassMixed
        # An `extend ActiveSupport::Concern` module's own DSL statements: a `class_methods` block files
        # its `def`s on `Owner::ClassMethods`, and an `included` / `prepended` block is kept for the includer, so the
        # statement puts no name on the includer by itself.
        CONCERN_DSL_CALLS = %i[class_methods included prepended].freeze
        # The ActiveSupport::Concern methods a project patch may redefine to change what the DSL does
        # ({.concern_patched?}).
        CONCERN_PATCH_NAMES = (CONCERN_DSL_CALLS + %i[append_features prepend_features]).freeze
        # The calls in a concern's body or `included` / `prepended` block read as putting no instance name on the
        # includer (#3895): the Rails callback and validation macros, by name, and `raise` / `fail`. It is an allowlist,
        # not a list of definers: every other call (`attr`, `undef_method`, `delegate`, `has_many`, `enum`, a project
        # macro) may define any name on the includer, one overriding its superclass's method included, and answers
        # every name. A name the project defines where a class body can call it is not inert ({.inert_call?}): a
        # project macro `after_foo` may define. A gem macro matching the pattern that defines an instance method is
        # read wrong.
        INERT_CALL = /\A(?:(?:before|after|around)(?:_[a-z0-9_]+)?|validates?(?:_[a-z0-9_]+)?|validate|raise|fail)\z/
        # The calls in the body of a patch's Concern DSL method that may define a name on the module the DSL runs on
        # or on its includer ({.definer_body?}); a string eval or a `send` of a computed name is read apart.
        PATCH_DEFINERS = %i[
          define_method define_singleton_method attr attr_reader attr_writer attr_accessor alias_method remove_method
          undef_method
        ].to_set.freeze
        PATCH_EVALS = %i[class_eval module_eval instance_eval class_exec module_exec instance_exec].to_set.freeze
        # The kept DSL blocks a patch's eval may run with a block argument ({.definer_call?}): ActiveSupport runs them
        # on the includer, so their calls are the concern's own hook-block calls, read apart.
        KEPT_BLOCKS = %i[@_included_block @_prepended_block].to_set.freeze
        # A method object a patch may call to reach a definer without naming the call (`method(:attr).call`,
        # `Module.instance_method(:define_method).bind_call(base, ...)`).
        METHOD_OBJECTS = %i[method public_method instance_method public_instance_method].to_set.freeze
        PATCH_SENDS = %i[send public_send __send__].to_set.freeze
        CONCERN = "ActiveSupport::Concern"
        CONCERN_GUARD_MEMO = :"<concern-patched>"
        MACRO_NAMES_MEMO = :"<macro-names>"
        MISSING_MEMO = :"<macro-missing>"
        # The classes whose instance methods every class object answers.
        CLASS_OBJECT_ANCESTORS = %w[Class Module Object Kernel BasicObject].to_set.freeze
        CONCERN_KEY = [DiscoveryIndex::ENVELOPE_HOOK_EXTEND_KIND, "ClassMethods", :const_get].freeze
        private_constant :CONCERN_DSL_CALLS, :CONCERN_PATCH_NAMES, :INERT_CALL, :PATCH_DEFINERS, :PATCH_EVALS,
                         :PATCH_SENDS, :KEPT_BLOCKS, :METHOD_OBJECTS, :CONCERN, :CONCERN_GUARD_MEMO,
                         :MACRO_NAMES_MEMO, :MISSING_MEMO,
                         :CLASS_OBJECT_ANCESTORS, :CONCERN_KEY

        module_function

        # Whether the module of `bucket` runs `extend ActiveSupport::Concern` in a project that leaves the concern
        # DSL as ActiveSupport writes it ({.concern_patched?}), so {.every_kind?} reads its calls by the allowlist.
        def concern?(scope, flavor, bucket)
          return false unless bucket&.key?(CONCERN_KEY)

          memo = ResolutionChain.class_mixed_every_memo(scope, flavor)
          memo[CONCERN_GUARD_MEMO] = concern_patched?(scope) unless memo.key?(CONCERN_GUARD_MEMO)
          memo[CONCERN_GUARD_MEMO] == false
        end

        # Whether the project may have changed what the concern DSL does: it defines one of {CONCERN_PATCH_NAMES} on
        # `ActiveSupport::Concern` itself, which may then do anything, or includes or prepends a module into it that
        # defines one whose body calls a definer ({.definer_body?}), or defines one without a `def` the walk can read.
        # A patch that keeps the DSL's own work (GitLab's `Gitlab::Patch::Prependable`: `super`, a `bind_call`, a
        # `singleton_class.prepend` and a `class_eval` of the kept block) leaves the narrowed read. An `extend` of
        # `ActiveSupport::Concern` reaches only its own singleton, whose `self.extended` stands ahead of it, and no
        # DSL method a concern calls.
        def concern_patched?(scope)
          return true if CONCERN_PATCH_NAMES.any? { |name| redefines?(scope, CONCERN, name) }

          ResolutionChain.direct_ancestors(scope, CONCERN, true).any? do |owner|
            CONCERN_PATCH_NAMES.any? { |name| patch_defines?(scope, owner, name) }
          end
        end

        def redefines?(scope, owner, name)
          scope.discovered_method?(owner, name, :instance) || !scope.user_def_for(owner, name).nil?
        end

        # Whether the patch module `owner` defines `name` so that it may define a name: a `def` whose body calls a
        # definer, or a definition with no `def` to read (an `attr_*`, a `define_method`).
        def patch_defines?(scope, owner, name)
          node = scope.user_def_for(owner, name)
          return scope.discovered_method?(owner, name, :instance) if node.nil?

          definer_body?(node.body)
        end

        # Whether `node` holds a direct definer call ({PATCH_DEFINERS}), a string eval, a `send` of a computed name
        # or of a definer's name, a `def`, an `alias` or an `undef`.
        def definer_body?(node)
          return false if node.nil?
          if node.is_a?(Prism::DefNode) || node.is_a?(Prism::AliasMethodNode) || node.is_a?(Prism::UndefNode)
            return true
          end
          return true if node.is_a?(Prism::CallNode) && definer_call?(node)

          node.compact_child_nodes.any? { |child| definer_body?(child) }
        end

        def definer_call?(call)
          first = call.arguments&.arguments&.first
          return true if PATCH_DEFINERS.include?(call.name)
          return evaluates_code?(call, first) if PATCH_EVALS.include?(call.name) || call.name == :eval
          return definer_name?(first) if PATCH_SENDS.include?(call.name)

          method_object_call?(call)
        end

        # Whether an eval call runs code the walk does not read: a string or other argument, or a block argument that
        # is not one of the kept DSL blocks ({KEPT_BLOCKS}). A literal block is read as part of the body.
        def evaluates_code?(call, first)
          return true unless first.nil? || first.is_a?(Prism::BlockArgumentNode)

          block = first || call.block
          return false unless block.is_a?(Prism::BlockArgumentNode)

          expression = block.expression
          !(expression.is_a?(Prism::InstanceVariableReadNode) && KEPT_BLOCKS.include?(expression.name))
        end

        # Whether `node`, a `send`'s or a method object's first argument, may name a definer: a computed name, or a
        # literal naming one of {PATCH_DEFINERS} or {PATCH_EVALS}.
        def definer_name?(node)
          return true unless node.is_a?(Prism::SymbolNode)

          name = node.unescaped.to_sym
          PATCH_DEFINERS.include?(name) || PATCH_EVALS.include?(name)
        end

        # Whether `call` calls a method object that may be a definer: `method(:attr_accessor).call(...)`,
        # `Module.instance_method(:define_method).bind_call(base, ...)`. GitLab's
        # `Module.instance_method(:prepend_features).bind_call(self, base)` names no definer.
        def method_object_call?(call)
          receiver = call.receiver
          return false unless receiver.is_a?(Prism::CallNode) && METHOD_OBJECTS.include?(receiver.name)

          definer_name?(receiver.arguments&.arguments&.first)
        end

        # Whether the entry `key` may put every name on an includer. In a concern ({.concern?}) a body call or a
        # hook-block call does not when it is one of the concern's own DSL statements (a body call only) or an inert
        # call ({.inert_call?}). The walk files an `included` / `prepended` block's call under both kinds, so the two
        # branches read each such call twice through the same {.inert_call?}; the hook-body branch alone decides a call
        # filed only as a hook-body call.
        def every_kind?(scope, flavor, key, concern)
          return false unless key.is_a?(Array) && EVERY_KINDS.include?(key.first)
          return true unless concern

          case key.first
          when DiscoveryIndex::ENVELOPE_HOOK_BODY_CALL_KIND then !inert_call?(scope, flavor, key[2])
          when DiscoveryIndex::ENVELOPE_BODY_CALL_KIND
            !CONCERN_DSL_CALLS.include?(key[1]) && !inert_call?(scope, flavor, key[1])
          else true
          end
        end

        # Whether the call `name` is read as putting no name on the includer: it matches {INERT_CALL} and the project
        # defines no method of that name a class body can call ({.macro_names}, so an unrelated class's instance
        # method `after` does not count). {Scope#project_method_name?} files the name's `defines:` edge first, so a
        # file that starts defining it re-checks the reader.
        def inert_call?(scope, flavor, name)
          return false unless INERT_CALL.match?(name.to_s)
          return false if missing_answers?(scope, flavor)
          return true unless scope.project_method_name?(name)

          !memoized(scope, flavor, MACRO_NAMES_MEMO) { macro_names(scope) }.include?(name.to_sym)
        end

        # {Scope#project_method_name?} files the `method_missing` edge first, as {.inert_call?} does for its name.
        def missing_answers?(scope, flavor)
          scope.project_method_name?(:method_missing) && memoized(scope, flavor, MISSING_MEMO) { missing_macro?(scope) }
        end

        def memoized(scope, flavor, key)
          memo = ResolutionChain.class_mixed_every_memo(scope, flavor)
          memo[key] = yield unless memo.key?(key)
          memo[key]
        end

        # Whether a `method_missing` may answer a receiverless call in a class body, so any inert-looking macro may be
        # a project one the tables do not hold: a singleton `method_missing` of a class (its subclasses inherit it) or
        # an instance one of a class every class object descends from ({CLASS_OBJECT_ANCESTORS}). A module's singleton
        # `method_missing` answers that module alone; a module's instance one reaches a class object only through an
        # `extend`, which is left out (the residual boundary in the approval entry).
        def missing_macro?(scope)
          singleton = scope.discovered_methods.any? do |owner, methods|
            methods.any? do |name, kind|
              name.to_sym == :method_missing &&
                (kind == :instance ? CLASS_OBJECT_ANCESTORS.include?(owner) : !declared_module?(scope, owner))
            end
          end
          singleton || scope.discovered_singleton_def_nodes.any? do |owner, methods|
            methods.each_key.any? { |name| name.to_sym == :method_missing } && !declared_module?(scope, owner)
          end
        end

        # The names the project defines where a receiverless call in a class body may reach them: a singleton method
        # of any owner, an instance method of a module (an `extend` puts it on a class object) or of a class every
        # class object descends from ({CLASS_OBJECT_ANCESTORS}), and any method of a `refine` block. An instance
        # method of any other class is left out: a class body does not call it.
        def macro_names(scope)
          names = Set.new
          scope.discovered_methods.each do |owner, methods|
            reach = macro_owner?(scope, owner)
            methods.each { |name, kind| names << name.to_sym if reach || kind != :instance }
          end
          scope.discovered_def_nodes.each do |owner, methods|
            methods.each_key { |name| names << name.to_sym } if macro_owner?(scope, owner)
          end
          [scope.discovered_singleton_def_nodes, scope.discovered_refinements].each do |table|
            table.each_value { |methods| methods.each_key { |name| names << name.to_sym } }
          end
          names.freeze
        end

        def macro_owner?(scope, owner) = CLASS_OBJECT_ANCESTORS.include?(owner) || declared_module?(scope, owner)

        private_class_method :concern?, :concern_patched?, :redefines?, :patch_defines?, :definer_body?, :definer_call?,
                             :evaluates_code?, :definer_name?, :method_object_call?, :every_kind?, :inert_call?,
                             :missing_answers?, :memoized, :missing_macro?, :macro_names, :macro_owner?
      end
    end
  end
end
