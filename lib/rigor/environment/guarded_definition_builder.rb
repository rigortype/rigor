# frozen_string_literal: true

require "rbs"

require_relative "../typing_state"
require_relative "core_overlay_tables"

module Rigor
  class Environment
    # Issue #4148 — a definition whose build asks for itself. A module's `singleton(T)` self type makes rbs build
    # `singleton(T)` while it builds the module, and `T` may lead back to it. rbs caches a definition only when its
    # build completes, so the second request starts over and the process runs out of stack.
    #
    # An `RBS::DefinitionError`, so every rescue of a definition-build failure catches it. Its message carries no
    # position or path, so it reads the same on a cold and a warm run.
    class RecursiveDefinitionError < ::RBS::DefinitionError
      # `side` is `:instance` or `:singleton`; `chain` is `[[side, type_name], …]`, first and last the same build.
      attr_reader :side, :type_name, :chain

      # @param through — `[[module_name, self_type_name], …]` for the links of the chain that pass through a
      #   mixed-in module's self type, which the chain itself does not name.
      def initialize(chain, through = [])
        @chain = chain
        @side, @type_name = chain.last
        links = chain.map { |link_side, name| link_side == :singleton ? "singleton(#{name})" : name.to_s }
        notes = through.map { |mixin, target| " (#{mixin} has the self type singleton(#{target}))" }.join
        super("definition of #{links.last} depends on itself: #{links.join(' -> ')}#{notes}")
      end
    end

    # The guard every definition in Rigor is built under: {.new} answers an `RBS::DefinitionBuilder` extended
    # with it. It records which `(side, class name)` builds are in progress and raises
    # {RecursiveDefinitionError} for a build requested while the same one is in progress. Every recursion in
    # rbs's builder passes through {#build_instance} or {#build_singleton}, and a finished build is cached, so a
    # re-entry is exactly a build that cannot finish.
    #
    # The record is a {TypingState} Resource, so it is per fiber: the language server builds through one loader
    # from several threads, and two of them building one class is not a loop.
    #
    # A module rather than a subclass, so the object stays rbs's builder: its caches are rbs's state, which
    # ADR-129's G4 does not walk, and the guard itself holds none.
    module GuardedDefinitionBuilder
      def self.new(env:) = ::RBS::DefinitionBuilder.new(env: env).extend(self)

      # The builds in progress, innermost last, each a frozen `[builder, side, type_name]`.
      IN_PROGRESS = TypingState.resource(
        :definition_builds_in_progress,
        read_exemption: :id_determined,
        reason: "the re-entry guard of rbs's definition builder, pushed and popped in place around each uncached build"
      )
      private_constant :IN_PROGRESS

      # rbs caches its definitions by the normalised name, so an alias and its target are one build, and a
      # cached one is answered without entering the record.
      def build_instance(type_name)
        return stand_in_owner(super, :initialize) unless loop_possible?

        name = env.normalize_module_name(type_name)
        instance_cache[name] || guarded(:instance, name) { stand_in_owner(super, :initialize) }
      end

      # `new` is the one singleton method rbs derives from `initialize`, owner included.
      def build_singleton(type_name)
        return stand_in_owner(super, :new) unless loop_possible?

        name = env.normalize_module_name(type_name)
        singleton_cache[name] || guarded(:singleton, name) { stand_in_owner(super, :new) }
      end

      private

      # Rewrites the owner of `definition`'s `method_name` where {CoreOverlayTables::OWNER_STAND_INS} names one, and
      # of every method it overrides. rbs caches the definition, and a rewritten one names no listed module.
      def stand_in_owner(definition, method_name)
        method = definition.methods[method_name]
        replacement = method && with_stand_in_owner(method)
        definition.methods[method_name] = replacement if replacement && !replacement.equal?(method)
        definition
      end

      # `method` itself when neither it nor a method it overrides is owned by a listed module.
      def with_stand_in_owner(method)
        above = method.super_method
        replaced_above = above && with_stand_in_owner(above)
        owned = method.defs.any? { |type_def| stand_in_for(type_def.defined_in) }
        return method unless owned || !replaced_above.equal?(above)

        defs = method.defs.map do |type_def|
          owner = stand_in_for(type_def.defined_in)
          owner ? type_def.update(defined_in: owner, implemented_in: owner) : type_def
        end
        method.update(super_method: replaced_above, defs: defs)
      end

      def stand_in_for(owner)
        name = owner && CoreOverlayTables::OWNER_STAND_INS[owner.to_s]
        name && ::RBS::TypeName.parse(name)
      end

      # rbs rejects every other way a build can ask for itself, so only a module's `singleton(T)` self type closes a
      # loop, and an env that declares none needs no record. A push refuses every open `type_of` capture (ADR-129's
      # `any` rule), and typing builds definitions, so the record is kept only where it can be read.
      def loop_possible?
        return @loop_possible unless @loop_possible.nil?

        @loop_possible = declares_singleton_self_type?
      end

      def declares_singleton_self_type?
        # rbs 3.x cannot parse a `singleton(…)` self type and has no class for one.
        return false unless defined?(::RBS::AST::Declarations::Module::SingletonSelf)

        env.class_decls.each_value.any? do |entry|
          entry.is_a?(::RBS::Environment::ModuleEntry) &&
            entry.self_types.any?(::RBS::AST::Declarations::Module::SingletonSelf)
        end
      end

      def guarded(side, name)
        state = TypingState.current
        stack = state.stack(IN_PROGRESS)
        # Another builder's entry is another build: its caches are not this one's.
        start = stack.index { |builder, *build| builder.equal?(self) && build == [side, name] }
        if start
          own = stack.drop(start).filter_map { |builder, *build| build if builder.equal?(self) }
          chain = own + [[side, name]]
          raise RecursiveDefinitionError.new(chain, mixins_between(chain))
        end

        state.push(IN_PROGRESS, [self, side, name].freeze)
        begin
          yield
        ensure
          # An exception must leave no mark, or the next build of this class reads as a loop.
          state.pop(IN_PROGRESS)
        end
      end

      # An instance build reads its own module's self types, so that link needs no note. Any other link into
      # `singleton(T)` comes from a module the build reads, and a singleton build never reads its own.
      def mixins_between(chain)
        chain.each_cons(2).flat_map do |(side, name), (next_side, target)|
          next [] unless next_side == :singleton
          next [] if side == :instance && singleton_self_type?(name, target)

          carriers = modules_read(side, name).select { |mixin| singleton_self_type?(mixin, target) }
          carriers.map { |mixin| [mixin, target] }
        end
      end

      # What `name` mixes in, and what each of those reaches through its instance self types.
      def modules_read(side, name)
        seen = Set.new
        queue = mixed_in(ancestor_builder.public_send(:"#{side}_ancestors", name))
        while (mixin = queue.shift)
          next unless seen.add?(mixin)

          instance_self_types(mixin).each { |type| queue.concat(mixed_in(ancestor_builder.instance_ancestors(type))) }
        end
        seen.to_a
      end

      def mixed_in(ancestors)
        ancestors.ancestors.grep(::RBS::Definition::Ancestor::Instance).map(&:name)
      end

      def instance_self_types(name)
        self_types = ancestor_builder.one_instance_ancestors(name).self_types || []
        names = self_types.grep(::RBS::Definition::Ancestor::Instance).map(&:name)
        names.reject(&:interface?).map { |type| env.normalize_module_name(type) }
      end

      # A class has no self types, so only a module answers true.
      def singleton_self_type?(name, target)
        self_types = ancestor_builder.one_instance_ancestors(name).self_types || []
        self_types.grep(::RBS::Definition::Ancestor::Singleton).any? { |type| type.name == target }
      end
    end
  end
end
