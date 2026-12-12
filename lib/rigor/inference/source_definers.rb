# frozen_string_literal: true

require_relative "../analysis/dependency_recorder"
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
    # Not read: what one object's singleton gains (`def s.to_int`, `s.extend(M)` with an `M` nothing declares), and a
    # subclass whose superclass is written through a constant alias (`S = String; class X < S`) and which names the
    # member nowhere.
    #
    # ADR-46 — each question files what its answer read whichever way it went: `defines:<member>`, the class and `mark:`
    # edges of each class asked, and the `subclass_of:` edges of the walk.
    class SourceDefiners
      # Every object is an instance of one of these, so a class below one is no reason for an argument of another class.
      ROOTS = %w[Object Kernel BasicObject].freeze
      private_constant :ROOTS

      # @param scope — the call site's scope, or nil
      # @return the reader, or nil with no scope, which proves nothing
      def self.reader(scope) = scope && new(scope)

      def initialize(scope)
        @scope = scope
        freeze
      end

      def call(name, member)
        return true if @scope.project_method_name?(member)
        return true if open_surface?(name, member)
        return !ObjectMixins.answer(@scope, member).nil? if name == ObjectMixins::OWNER
        return false if ROOTS.include?(name) || @scope.environment&.rbs_module?(name)

        RefinedDispatch::OwnMethod.each_subclass(@scope, name, possible_only: true) do |subclass|
          return true if open_surface?(subclass, member)
        end
        false
      end

      private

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
