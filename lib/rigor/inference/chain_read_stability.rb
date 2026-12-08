# frozen_string_literal: true

require "prism"

require_relative "../analysis/dependency_recorder"
require_relative "../effects/catalog"
require_relative "../effects/object_effects"
require_relative "../rbs_extended"
require_relative "../type"
require_relative "external_ancestor_resolution"
require_relative "project_method_ownership"
require_relative "refined_dispatch/own_method"
require_relative "self_call_ivar_writes"

module Rigor
  module Inference
    # Issue #3807 — is a call on a narrowed root a read that leaves the root's method-chain facts true?
    #
    # {IndexedNarrowing.invalidate_chain_after_call} drops every `(o, *)` fact after any call on `o`, the narrowed
    # reader's own call included, so `return unless o.r.is_a?(String); x = o.r; s = o.r` read `s` back as the
    # declared `String?`. A fact survives a call only on positive proof that the call writes nothing of the receiver
    # and answers the same value when it is made again. {.stable_read?} is that proof, and every case it cannot
    # prove is a no, which is the drop the engine made before:
    #
    # - **the call's shape**: a plain `o.m`, with no argument, no block and no `&.`;
    # - **the receiver**: one nominal class, with no `refine` block defining the name anywhere in the project;
    # - **a core reader**: the receiver's class has a row for the selector in the object-effects table that says the
    #   call only reads its receiver (ADR-135), the effect catalogue answers the call with no label and no receiver
    #   mutation (ADR-103: `Array#sample` is `nondet.random`, `IO#gets` is `io`), and the project defines the name
    #   neither on the class nor on a subclass of it;
    # - **a declared reader**: every overload of the receiver's RBS method carries `%a{pure}` (ADR-103), whose
    #   overrides the Liskov check holds to the same bound;
    # - **a project reader**: the one definition every instance of the class runs
    #   ({SelfCallIvarWrites.sole_definition}) is a `def` whose whole body is one instance-variable read, or is no
    #   `def` at all while the owner's RBS declares the name an `attr_reader` or `attr_accessor`.
    #
    # An attribute macro the project writes with no RBS attribute member is not proven: the discovery tables record
    # an `attr_reader`, a `define_method` and an alias alike, as a name with no body.
    module ChainReadStability
      READS = ["reads"].freeze
      private_constant :READS

      module_function

      # Whether `call_node`, a call on the stable root `call_node.receiver`, is proven to read without writing and
      # to answer the same value when repeated. `scope` is the scope after the call.
      def stable_read?(call_node, scope)
        return false unless plain_read?(call_node)

        receiver_type = scope.type_of(call_node.receiver)
        return false unless receiver_type.is_a?(Type::Nominal)

        name = call_node.name
        return false if refined?(name, scope)

        class_name = receiver_type.class_name.to_s
        return true if declared_pure?(class_name, name, scope)

        if ProjectMethodOwnership.defines?(class_name, name, :instance, scope)
          project_reader?(receiver_type, name, scope)
        else
          core_reader?(class_name, name) && !subclass_defines?(class_name, name, scope)
        end
      rescue StandardError # a lookup that raised proves nothing
        false
      end

      def plain_read?(call_node)
        call_node.is_a?(Prism::CallNode) && call_node.block.nil? && call_node.arguments.nil? &&
          !call_node.safe_navigation?
      end

      # Whether a `refine` block of the project defines `name`, or defines names the walk could not read. An
      # in-effect refinement may answer the call ahead of the method the proof reads, so any row of the name gives
      # the proof up. The answer reads every file's refinements, so it records the name edges either way.
      def refined?(name, scope)
        wildcard = Scope::DiscoveryIndex::REFINEMENT_WILDCARD
        if Analysis::DependencyRecorder.active?
          Analysis::DependencyRecorder.read_name(:refinement, name)
          Analysis::DependencyRecorder.read_name(:refinement, wildcard)
        end
        scope.discovered_refinements.any? { |_refined, methods| methods.key?(name) || methods.key?(wildcard) }
      end

      # Whether every overload of `class_name#name`'s RBS declaration carries `%a{pure}`.
      def declared_pure?(class_name, name, scope)
        definition = ExternalAncestorResolution.method_definition(class_name, name, :instance, scope: scope)
        defs = definition.respond_to?(:defs) ? definition.defs : nil
        return false if defs.nil? || defs.empty?

        defs.all? { |type_def| pure_annotations?(type_def) }
      end

      def pure_annotations?(type_def)
        member = type_def.member
        annotations = type_def.each_annotation.to_a
        annotations += member.annotations if annotations.empty? && member.respond_to?(:annotations)
        annotations.any? { |annotation| RbsExtended.pure_annotation?(annotation.string) }
      end

      # Whether the object-effects table and the effect catalogue both say `class_name#name` reads its receiver and
      # touches nothing else. A class or selector either table has no word on is not proven. An `Enumerable` row
      # answers through the class's own `each`, which runs the same way twice only on a carrier that holds its
      # parts (the table's `positions:`): `Enumerator#first` runs its generator again, and reads another line of an
      # IO it wraps.
      def core_reader?(class_name, name)
        table = Effects::ObjectEffects::TABLE
        return false unless table.ancestry.key?(class_name)

        row = table.row(class_name, name)
        return false if row.nil? || row.values("receiver") != READS
        return false if row.owner == "Enumerable" && !table.positions.key?(class_name)

        entry = Effects::Catalog.default.lookup(class_name, name.to_s)
        !entry.nil? && entry.labels.empty? && !entry.mutates_receiver?
      end

      # Whether a project subclass of `class_name`, or a project class whose superclass the tables do not know,
      # answers `name` with a definition of the project's.
      def subclass_defines?(class_name, name, scope)
        RefinedDispatch::OwnMethod.each_subclass(scope, class_name, possible_only: true) do |subclass|
          return true if ProjectMethodOwnership.defines?(subclass, name, :instance, scope)
        end
        false
      end

      def project_reader?(receiver_type, name, scope)
        owner, def_node = SelfCallIvarWrites.sole_definition(receiver_type, name, scope)
        return false if owner.nil?
        return ivar_reader_def?(def_node) unless def_node.nil?

        scope.discovered_method?(owner, name, :instance) && declared_attribute?(owner, name, scope)
      end

      # `def r = @r` and `def r; @r; end`: no parameter, and a body that is one instance-variable read.
      def ivar_reader_def?(def_node)
        return false unless def_node.is_a?(Prism::DefNode) && def_node.receiver.nil? && def_node.parameters.nil?

        body = def_node.body
        body = body.body.first if body.is_a?(Prism::StatementsNode) && body.body.size == 1
        body.is_a?(Prism::InstanceVariableReadNode)
      end

      # Whether `owner`'s own RBS declares `name` with an `attr_reader` or `attr_accessor` member.
      def declared_attribute?(owner, name, scope)
        definition = ExternalAncestorResolution.method_definition(owner, name, :instance, scope: scope)
        return false if definition.nil? || !ExternalAncestorResolution.declared_on_class?(definition, owner)

        defs = definition.defs
        !defs.empty? && defs.all? do |type_def|
          member = type_def.member
          member.is_a?(::RBS::AST::Members::AttrReader) || member.is_a?(::RBS::AST::Members::AttrAccessor)
        end
      end
    end
  end
end
