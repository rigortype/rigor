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
        PATCH_EVALS = %i[class_eval module_eval instance_eval].to_set.freeze
        PATCH_SENDS = %i[send public_send __send__].to_set.freeze
        CONCERN = "ActiveSupport::Concern"
        CONCERN_GUARD_MEMO = :"<concern-patched>"
        MACRO_NAMES_MEMO = :"<macro-names>"
        # The classes whose instance methods every class object answers.
        CLASS_OBJECT_ANCESTORS = %w[Class Module Object Kernel BasicObject].to_set.freeze
        CONCERN_KEY = [DiscoveryIndex::ENVELOPE_HOOK_EXTEND_KIND, "ClassMethods", :const_get].freeze
        private_constant :CONCERN_DSL_CALLS, :CONCERN_PATCH_NAMES, :INERT_CALL, :PATCH_DEFINERS, :PATCH_EVALS,
                         :PATCH_SENDS, :CONCERN, :CONCERN_GUARD_MEMO, :MACRO_NAMES_MEMO,
                         :CLASS_OBJECT_ANCESTORS, :CONCERN_KEY

        module_function

        # Whether the module of `bucket` runs `extend ActiveSupport::Concern` in a project that leaves the concern
        # DSL as ActiveSupport writes it ({.concern_patched?}), so {.every_kind?} reads its calls by the allowlist.
        def concern?(scope, flavor, bucket)
          return false unless bucket&.key?(CONCERN_KEY)

          memo = ResolutionChain.class_mixed_every_memo(scope, flavor)
          memo.fetch(CONCERN_GUARD_MEMO) { memo[CONCERN_GUARD_MEMO] = concern_patched?(scope, flavor) } == false
        end

        # Whether the project may have changed what the concern DSL does: it defines one of {CONCERN_PATCH_NAMES} on
        # `ActiveSupport::Concern` itself, which may then do anything, or mixes a module into it that defines one
        # whose body calls a definer ({.definer_body?}), or defines one without a `def` the walk can read. A patch
        # that keeps the DSL's own work (GitLab's `Gitlab::Patch::Prependable`: `super`, a `bind_call`, a
        # `singleton_class.prepend` and a `class_eval` of the kept block) leaves the narrowed read.
        def concern_patched?(scope, flavor)
          return true if CONCERN_PATCH_NAMES.any? { |name| redefines?(scope, CONCERN, name) }

          resolver = ResolutionChain.resolver_for(scope, flavor)
          discovery = scope.discovery
          raws = [discovery.discovered_includes, discovery.discovered_prepends, discovery.discovered_extends]
                 .flat_map { |table| table[CONCERN] || [] }
          raws.uniq.any? do |raw|
            owner = resolver.resolve_one(CONCERN, raw)
            !owner.nil? && CONCERN_PATCH_NAMES.any? { |name| patch_defines?(scope, owner, name) }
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
          if PATCH_EVALS.include?(call.name) || call.name == :eval
            return !first.nil? && !first.is_a?(Prism::BlockArgumentNode)
          end
          return false unless PATCH_SENDS.include?(call.name)

          !first.is_a?(Prism::SymbolNode) || PATCH_DEFINERS.include?(first.unescaped.to_sym) ||
            PATCH_EVALS.include?(first.unescaped.to_sym)
        end

        # Whether the entry `key` may put every name on an includer. In a concern ({.concern?}) a body call or a
        # hook-block call does not when it is one of the concern's own DSL statements (a body call only) or an inert
        # call ({.inert_call?}).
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
        # defines no method of that name a class body can call ({.macro_names}). {Scope#project_method_name?} files the
        # name's `defines:` edge first, so a file that starts defining it re-checks the reader.
        def inert_call?(scope, flavor, name)
          return false unless INERT_CALL.match?(name.to_s)
          return true unless scope.project_method_name?(name)

          memo = ResolutionChain.class_mixed_every_memo(scope, flavor)
          !memo.fetch(MACRO_NAMES_MEMO) { memo[MACRO_NAMES_MEMO] = macro_names(scope) }.include?(name.to_sym)
        end

        # The names the project defines where a class body's receiverless call may reach them: a singleton method of
        # any owner, an instance method of a module (which an `extend` puts on a class object) or of a class every
        # class object descends from ({CLASS_OBJECT_ANCESTORS}), and any method of a `refine` block. An instance
        # method of any other class is not called by a class body (`Packages::BuildInfosFinder#after`).
        def macro_names(scope)
          names = Set.new
          singleton = DiscoveryIndex::METHOD_KIND_BOTH
          scope.discovered_methods.each do |owner, methods|
            reach = macro_owner?(scope, owner)
            methods.each { |name, kind| names << name.to_sym if reach || kind == :singleton || kind == singleton }
          end
          scope.discovered_def_nodes.each do |owner, methods|
            methods.each_key { |name| names << name.to_sym } if macro_owner?(scope, owner)
          end
          [scope.discovered_singleton_def_nodes, scope.discovered_refinements].each do |table|
            table.each_value { |methods| methods.each_key { |name| names << name.to_sym } }
          end
          names.freeze
        end

        def macro_owner?(scope, owner)
          CLASS_OBJECT_ANCESTORS.include?(owner) || declared_module?(scope, owner)
        end

        private_class_method :concern?, :concern_patched?, :redefines?, :patch_defines?, :definer_body?, :definer_call?,
                             :every_kind?, :inert_call?, :macro_names, :macro_owner?
      end
    end
  end
end
