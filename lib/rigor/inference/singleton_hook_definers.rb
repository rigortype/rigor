# frozen_string_literal: true

module Rigor
  module Inference
    # The Ruby hooks that may define a singleton method on a class ahead of a `def self.x` the class only inherits,
    # read by `CallLadder::ProjectSingleton`'s withholding: when one may run, the inherited `def` is withheld and the
    # call types `Dynamic`. Neither reads which name the hook defines, as the `extended` arm does not.
    #
    # - An `inherited` hook anywhere on the chain past the receiver's own entry runs when the receiver's class is
    #   created (`def self.inherited(s) = s.define_singleton_method(:x)`): a class's `def self.inherited`, or an
    #   `inherited` an extended module defines.
    # - Issue #3373 — a module's `def self.included(base)` hook runs when a class nearer than the `def`'s owner
    #   includes it (`base.define_singleton_method(:x) { … }`). A module the class prepends counts too: the
    #   de-duplicated mixin table cannot tell `include M; prepend M`, which runs `included`, from a lone `prepend M`,
    #   which runs `prepended` only, so the lone `prepend` is withheld as well.
    module SingletonHookDefiners
      module_function

      def ahead?(chain, receiver, owner, scope)
        (receiver != owner && inherited_hook?(chain, receiver, scope)) || included_hook?(chain, owner, scope)
      end

      def inherited_hook?(chain, receiver, scope)
        chain.entries.any? do |entry|
          next false if entry.external? || entry.name == receiver

          if entry.side == :singleton
            !scope.singleton_def_for(entry.name, :inherited).nil?
          else
            scope.discovered_method?(entry.name, :inherited, :instance)
          end
        end
      end

      def included_hook?(chain, owner, scope)
        resolver = Scope::ResolutionChain.resolver_for(scope, chain.flavor)
        chain.level_classes.each do |klass|
          next if klass.nil?
          return false if klass == owner

          return true if includes_hooked_module?(scope, resolver, klass)
        end
        false
      end

      def includes_hooked_module?(scope, resolver, klass)
        (scope.discovery.discovered_includes[klass] || []).any? do |raw|
          mixin = resolver.resolve_declared(klass, raw)
          !mixin.nil? && !scope.singleton_def_for(mixin, :included).nil?
        end
      end
    end
  end
end
