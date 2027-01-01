# frozen_string_literal: true

require_relative "../typing_state"

module Rigor
  class Environment
    # Small hierarchy oracle backed by RBS instance definitions.
    class RbsHierarchy
      TypingState.memo_field(self, :@ancestor_names_cache, :@class_ordering_cache,
                             reason: "keyed on the class names; answered from the loader's RBS environment, fixed " \
                                     "for the loader's lifetime")

      # Orders two classes by their RBS ancestor lists, each of which names the class itself.
      #
      # An RBS class alias (`class Mutex = Thread::Mutex`) shares its target's list, and every list names the target
      # only. A signature resolves `Mutex` to `Thread::Mutex` while a guard in the program spells it `Mutex`, so the
      # two names are one class here, and a subclass of either is a subclass of both.
      def self.order(lhs, lhs_ancestors, rhs, rhs_ancestors)
        return :equal if lhs_ancestors == rhs_ancestors
        return :subclass if descends?(lhs_ancestors, rhs, rhs_ancestors)
        return :superclass if descends?(rhs_ancestors, lhs, lhs_ancestors)

        :disjoint
      end

      # `name` missing from its own list is an alias, whose target a descendant reaches with the rest of that list.
      def self.descends?(ancestors, name, name_ancestors)
        return true if ancestors.include?(name)

        !name_ancestors.include?(name) && (name_ancestors - ancestors).empty?
      end
      private_class_method :descends?

      def initialize(loader)
        @loader = loader
        @ancestor_names_cache = {}
        @class_ordering_cache = {}
      end

      def class_ordering(lhs, rhs)
        lhs = normalize_name(lhs)
        rhs = normalize_name(rhs)
        return :equal if lhs == rhs

        key = [lhs, rhs]
        return @class_ordering_cache[key] if @class_ordering_cache.key?(key)

        @class_ordering_cache[key] = compute_class_ordering(lhs, rhs)
      end

      private

      attr_reader :loader

      def compute_class_ordering(lhs, rhs)
        return :unknown unless loader.class_known?(lhs) && loader.class_known?(rhs)

        lhs_ancestors = ancestor_names(lhs)
        rhs_ancestors = ancestor_names(rhs)
        return :unknown if lhs_ancestors.empty? || rhs_ancestors.empty?

        self.class.order(lhs, lhs_ancestors, rhs, rhs_ancestors)
      end

      # Issue #696 review, second pass — the ancestry lookup lives in {RbsLoader#ancestor_names_for}.
      # Read directly from `Cache::RbsClassAncestorTable`, the same question gave 504 failed classes on a
      # cold store, 0 on a warm one and 2 with no store, and the cold answer was cached into the run result.
      # Through the loader, both cache states are marked as Rigor's own demand, so ordering two classes
      # never reaches the "which classes failed to build" diagnostic. The cache-state branch stays behind
      # the loader (it is worth 50x on the warm path); this method keeps only its per-name memo.
      def ancestor_names(class_name)
        key = normalize_name(class_name)
        return @ancestor_names_cache[key] if @ancestor_names_cache.key?(key)

        @ancestor_names_cache[key] = loader.ancestor_names_for(key)
      end

      # Allocates only when there is a prefix to strip (see `Environment#normalize_class_name`).
      def normalize_name(name)
        name = name.to_s
        name.start_with?("::") ? name.delete_prefix("::") : name
      end
    end
  end
end
