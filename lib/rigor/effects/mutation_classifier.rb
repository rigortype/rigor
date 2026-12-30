# frozen_string_literal: true

require "prism"

require_relative "memo_shape"
require_relative "../inference/mutation_widening"
require_relative "label_set"
require_relative "local_ownership"
require_relative "object_effects"

module Rigor
  module Effects
    # Decides whether a call mutates its receiver, and — when it does — which `mutate.*` label that earns
    # (ADR-103 WD4 / WD14).
    #
    # Two independent questions, both answered conservatively:
    #
    # 1. **Is this a mutation?** Only when the selector says so beyond doubt. `[]=` and an attribute writer
    #    are writes on every receiver; `<<` and the bang family are claimed only when the typer named the
    #    receiver's class, because `n << 2` is a bit shift and `io << "x"` is output. A wrong label in the
    #    proven lane is worse than a missing one — the proven lane is the one a verdict may read (ADR-5).
    # 2. **Who owns the receiver?** `self` and its ivars are `writes-this` (`writes-global` in singleton
    #    context), a class variable is `writes-global`, a parameter is `writes-args` (except a read
    #    of a `*rest` or `**opts` container nothing else holds yet, {SplatContainers}), a frame-owned
    #    local earns no label, and neither does a receiver that is itself an allocation (`{}.compare_by_identity`,
    #    `raw.dup.force_encoding(e)`) by the local rule's own witness ({LocalOwnership.allocation?}): each
    #    evaluation is a new object no caller holds yet. **Anything else answers nil**, and the caller records an
    #    `unknown-ownership` taint rather than a proven bare `mutate`: Ruby's ownership is a dataflow
    #    question, and a proven parent label on a fresh-but-unproven receiver would put findings on correct
    #    code (WD14).
    class MutationClassifier
      # The only selectors a mutation may be claimed from without knowing the receiver's class.
      UNIVERSAL_MUTATORS = %i[[]=].to_set.freeze

      # `foo=`, and deliberately not `==` / `<=` / `!=` / `===`.
      ATTRIBUTE_WRITER = /\A[a-z_][A-Za-z0-9_]*=\z/

      # Every Hash method that mutates its receiver: the union of two widening tables that answer different
      # questions of a `HashShape` (the pair set; what a read of the pairs answers). Either is a write to the
      # receiver, so either counts. `compare_by_identity` lives only in the second, and it raises `FrozenError`
      # on a frozen hash as `h.clear` does, so a method whose one effect is that call must still read as mutating.
      #
      # `rehash` is in neither table because it changes no read a shape can state: a shape's keys are literals, which
      # a rebuild never merges. It still rebuilds the receiver's table in place, and it is the one name spelt here.
      HASH_MUTATORS = Ractor.make_shareable(Rigor::Effects::ObjectEffects.selector_set(:hash_mutators))

      LABELS = {
        self_state: LabelSet.new(["writes-this"]),
        static: LabelSet.new(["writes-global"]),
        instance: LabelSet.new(["writes-args"]),
        # A write into an object the frame allocated is no effect (ADR-103 WD21, as PHPStan lets pure code
        # write its own locals): the empty set, which is not the `nil` an unknown owner answers.
        local: LabelSet::EMPTY
      }.freeze

      def initialize(singleton:, parameters:, owned_locals:, private_reads: Set.new)
        @singleton = singleton
        @parameters = parameters
        @owned_locals = owned_locals
        @private_reads = private_reads
      end

      # Whether `node` mutates its receiver. `receiver_class` is the class the typer projected the
      # receiver's type to, or nil when it projected to none.
      def mutating?(node, receiver_class)
        name = node.name
        return true if UNIVERSAL_MUTATORS.include?(name) || ATTRIBUTE_WRITER.match?(name.to_s)

        # The per-class sets are the hand-audited ones the widening rules maintain, cited rather than re-derived
        # (ADR-103 WD3): a list kept here drifted from the widening's, and missed `force_encoding`.
        case receiver_class
        when "Array" then Inference::MutationWidening::ARRAY_MUTATORS.include?(name)
        when "Hash" then HASH_MUTATORS.include?(name)
        when "String" then Inference::StringMutation::MUTATORS.include?(name)
        when "Set" then Inference::SetMutation::MUTATORS.include?(name)
        else false
        end
      end

      # The label a mutation of `receiver` earns, or nil when ownership is not provable.
      def label_for(receiver)
        LABELS[ownership(receiver)]
      end

      private

      def ownership(receiver)
        case receiver
        when nil, Prism::SelfNode, Prism::InstanceVariableReadNode
          @singleton ? :static : :self_state
        when Prism::ClassVariableReadNode then :static
        when Prism::LocalVariableReadNode then local_ownership(receiver)
        else :local if LocalOwnership.allocation?(receiver, singleton: @singleton)
        end
      end

      def local_ownership(receiver)
        return :local if @private_reads.include?(receiver)

        name = receiver.name.to_s
        return :instance if @parameters.include?(name)
        return :local if @owned_locals.include?(name)

        nil
      end
    end
  end
end
