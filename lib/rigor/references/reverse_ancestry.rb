# frozen_string_literal: true

require_relative "mixin_scan"

module Rigor
  module References
    # ADR-136 WD3 — reverse ancestry over the request's fold: for a class or module side, the project sides that have
    # it as an ancestor (its subclasses, its includers and prependers, and the class objects that extend it), and
    # whether a module's includer set is open.
    #
    # The fold is read through `Scope::ResolutionChain`, Ruby's ancestry over the tables the bundles fold into: every
    # project class and module's chain, on both sides, is inverted once. A side is a pair `[name, side]`, `side`
    # `:instance` or `:singleton`; an extended module reaches a class object's singleton chain on its instance side.
    #
    # **Open includer sets.** A module's includer set is open when it carries the object-extended mark, or when a
    # mixin call off a constant and off lexical `self` names it or could ({MixinScan}). This is the one reader of that
    # fact for R3 (WD3 "one fact, one reader"); `spec/rigor/references/reverse_ancestry_spec.rb` pins that it agrees
    # with the definition reader's (`DefinerCandidates`' unnamed and object-extended modules) on the definition
    # fixtures `h5`, `h6`, `h7`, `h7b` and `ty2`.
    class ReverseAncestry
      SIDES = %i[instance singleton].freeze

      # @param scope — the request's seeded scope.
      # @param mixins — the {MixinScan::Found} of every Ruby file of the corpus.
      def initialize(scope, mixins)
        @scope = scope
        @opened = mixins.flat_map(&:opened).uniq
        @anywhere = mixins.any? { |found| !found.anywhere.empty? } || any_module?
        @descendants = Hash.new { |hash, key| hash[key] = Set.new }
        @truncated = false
        invert
      end

      # The project sides that have `[name, side]` as a proper ancestor, transitively.
      def descendants(name, side) = @descendants.fetch([name, side], EMPTY).to_a

      # True when some chain was cut at its budget: a descendant may sit past the cut, so the sets above may miss one.
      def truncated? = @truncated

      # Whether `name` is a module the project declares.
      def module?(name)
        @scope.parameter_envelopes_of(name).key?(Scope::DiscoveryIndex::ENVELOPE_MODULE_MARK)
      end

      # Whether the module `name`'s includer set is open (above). Always false for a class. The mark is a guard beside
      # the scan: every `extend` the indexer marks a module for is a mixin call the scan reads as opening it.
      def open?(name)
        return false unless module?(name)
        return true if @scope.parameter_envelopes_of(name).key?(Scope::DiscoveryIndex::ENVELOPE_OBJECT_EXTENDED_MARK)

        opened?(name)
      end

      # Whether a mixin call off a constant and off lexical `self` names `name` or could. For a module the tables do
      # not declare (one in a file the fold did not read), this is the whole test.
      def opened?(name) = @anywhere || @opened.any? { |spelling| MixinScan.names?(spelling, name) }

      # Whether a mixin call off a constant and off lexical `self` may name a module whose name ends in `segment`.
      def opened_segment?(segment) = @anywhere || @opened.any? { |spelling| spelling.split("::").last == segment }

      # Every project class and module: each one the tables declare, or record a method of.
      def project_names = (@project_names ||= (@scope.discovered_classes.keys | @scope.discovered_methods.keys))

      # Whether any mixin call could add any module anywhere (a non-constant argument).
      def anywhere? = @anywhere

      # The chain of `[name, side]`, for the readers that need its project entries.
      def chain(name, side) = Scope::ResolutionChain.for(@scope, name, side, :methods)

      # Whether the tables cannot place `[name, side]` among its ancestors: its chain is cut, or ends in a superclass
      # written as an expression or created by a constant write (`class K < pick_base`, `K = Class.new(Item)`), which
      # may be any class of the project.
      def unplaced?(name, side)
        chain = chain(name, side)
        chain.truncated? || chain.opaque_tail?(@scope)
      end

      # The project entries of `[name, side]`'s chain, the side itself first, as sides.
      def ancestors(name, side)
        chain(name, side).entries.reject(&:external?).map { |entry| [entry.name, entry.side] }
      end

      EMPTY = Set.new.freeze
      private_constant :EMPTY

      private

      # A mixin may add any module: some spelling a mixin call off a constant and off lexical `self` names is one the
      # constant census binds, or a namespace of it is (a constant alias), or an object extension the indexer marked
      # is (`Inference::DefinerCandidates.extension_of_any_module?`, the candidate set's reader). A spelling of a
      # constant path the project neither declares nor writes (`config.include FactoryBot::Syntax::Methods`) is a
      # library's module: it opens nothing. The second test is a guard beside the first: the scan reads every Ruby
      # file of the corpus, the indexer the configured ones, so every call the indexer marks the scan has read.
      def any_module?
        @opened.any? { |spelling| Inference::ObjectExtensions.undeclared_spelling?(@scope, spelling) } ||
          Inference::DefinerCandidates.extension_of_any_module?(@scope)
      end

      def invert
        project_names.each do |name|
          SIDES.each do |side|
            chain = chain(name, side)
            @truncated ||= chain.truncated?
            chain.entries.each do |entry|
              next if entry.external? || (entry.name == name && entry.side == side)

              @descendants[[entry.name, entry.side]] << [name, side]
            end
          end
        end
      end
    end
  end
end
