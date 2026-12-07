# frozen_string_literal: true

require "rbs"

module Rigor
  module RbsExtended
    # Issue #3795 — resolves a class name a `rigor:v1:` payload spells (`non-empty-array[Inner]`, `x is Inner`,
    # `App[json::value, Inner]`) where RBS resolves the signature beside it: the declaration file's `use` clauses
    # first, then the lexical nesting of the declaration that holds the annotated member, innermost first, then the
    # top level. Inside `module Outer; class User`, `Inner` is `Outer::User::Inner`, then `Outer::Inner`, then
    # `::Inner`; inside a compact `class Outer::User` it is `Outer::User::Inner`, then `::Inner`, as in Ruby. A
    # qualified name resolves its first segment that way and then must exist under it, as Ruby's constant lookup does.
    #
    # A candidate holds when RBS declares it or, given a scope, when the project's Ruby source does (a class no
    # signature declares). The nearest candidate that holds wins. Each source-side check files the candidate's
    # `class:` name edge (ADR-46), held or absent, so a reader is re-checked when a candidate class appears or
    # disappears in another file. What is memoised is the RBS side only, the lookup plan per name: the source
    # side is asked again on each call, so nothing per-file is retained. The answer is `nil`, which makes the payload
    # unresolved (`dynamic.rbs-extended.unresolved`), for a name no candidate holds and for a bare name that is a type
    # parameter of the method or the declaration. Without a scope a name no signature declares keeps its spelling,
    # as before #3795, since only the scope knows the project's source classes.
    class PayloadNames
      # The resolver for `annotation` on `method_def`, or `nil` when there is nothing to resolve against: no RBS
      # environment, or a method definition that is not RBS's (a test double answering only `#annotations`). A
      # `nil` keeps the payload's class names as written. Memoised per annotation on the loader, whose environment
      # is immutable for its lifetime.
      def self.for(method_def, annotation, environment)
        loader = environment&.rbs_loader
        return nil if loader.nil? || !method_def.respond_to?(:defs)

        state = loader.payload_names_state
        state[:memo].fetch(annotation) { state[:memo][annotation] = new(state, method_def, annotation) }
      end

      # A {PayloadNames} with a scope, and so the project's source classes, in reach, answering `#resolve(name)`.
      Bound = Data.define(:names, :scope) do
        def resolve(name) = names.resolve(name, scope)
      end

      def initialize(state, method_def, annotation)
        @state = state
        @method_def = method_def
        @annotation = annotation
        @plans = {}
      end

      # {Bound} to `scope`, or `self` without a scope.
      def bind(scope)
        scope ? Bound.new(self, scope) : self
      end

      # @param name — a class name as the payload spells it (`Inner`, `Outer::Inner`, `::Inner`).
      # @param scope — the call site's scope, whose `#declared_class?` answers for the project's source classes, or
      #   nil.
      # @return the absolute name without its leading `::`, or `nil` when no class answers to it.
      def resolve(name, scope = nil)
        plan = @plans.fetch(name) { @plans[name] = plan_for(name) }
        return nil if plan.nil?

        answers = plan.map { |steps| walk(steps, scope) }.uniq
        # Defensive: the declarations holding one member read a name one way with real RBS (a member belongs to one
        # declaration); should two readings ever differ, neither is taken.
        return nil unless answers.size == 1

        answer = answers.first
        return answer unless answer == :miss

        scope ? nil : name.delete_prefix("::")
      end

      # `[nesting, decl]` for each declaration of `entry`, across the supported RBS range, where `nesting` lists the
      # absolute names of the declaration's body context, innermost first. RBS 4.x stores the context a declaration
      # appears in (`context_decls`), so the body appends the entry's own name, as `RBS::Environment#insert_rbs_decl`
      # does. RBS 3.x's `MultiEntry::D#context` already includes the declaration, and a single entry (an interface)
      # carries its context beside its one declaration.
      def self.contexts_and_declarations(entry)
        if entry.respond_to?(:context_decls)
          entry.context_decls.map { |context, decl| [[entry.name.to_s, *nesting_of(context)], decl] }
        elsif entry.respond_to?(:decls)
          entry.decls.map { |d| [nesting_of(d.context), d.decl] }
        elsif entry.respond_to?(:context) && entry.respond_to?(:decl)
          [[[entry.name.to_s, *nesting_of(entry.context)], entry.decl]]
        else
          []
        end
      end

      # The names an RBS resolver context (`[outer, name]`, nested; `false` for a step that adds none) holds,
      # innermost first.
      def self.nesting_of(context)
        names = []
        while context
          context, inner = context
          names << inner.to_s if inner
        end
        names
      end

      private

      # Per reading, the `[head, full]` candidate pairs `name` is looked up through, nearest first: `head` is the first
      # segment under a prefix of the nesting, `full` the whole name under it. `nil` when the name is not a class
      # name or is a bare type parameter.
      def plan_for(name)
        type_name = parse(name)
        return nil if type_name.nil?

        readings = readings_of_member
        return nil if !type_name.absolute? && type_name.namespace.empty? &&
                      readings.any? { |reading| reading[:type_params].include?(type_name.name) }

        readings.map { |reading| steps_of(type_name, reading) }
      end

      def parse(name)
        type_name = ::RBS::TypeName.parse(name)
        type_name.class? ? type_name : nil
      rescue ::StandardError
        nil
      end

      def steps_of(type_name, reading)
        type_name = reading[:use_map].resolve(type_name) if reading[:use_map]
        head, *tail = [*type_name.namespace.path, type_name.name].map(&:to_s)
        prefixes = type_name.absolute? ? [nil] : [*reading[:nesting].map { |n| n.delete_prefix("::") }, nil]
        prefixes.map do |prefix|
          head_name = prefix ? "#{prefix}::#{head}" : head
          [head_name, [head_name, *tail].join("::")]
        end
      end

      # The class one reading's steps name: the first step whose head holds decides, and its whole name must hold.
      # `:miss` when none does.
      def walk(steps, scope)
        steps.each do |head, full|
          next unless known(head, scope)

          return known(full, scope) || :miss
        end
        :miss
      end

      # The canonical name of `name` (absolute, without `::`) when RBS declares it, through a class alias too, or
      # when the project's source does; nil otherwise. The source check files the name's `class:` edge.
      def known(name, scope)
        rbs = (@state[:rbs_names] ||= {})
        declared = rbs.fetch(name) { rbs[name] = rbs_name(name) }
        return declared if declared
        return nil if scope.nil?

        Analysis::DependencyRecorder.read_last_segment(:class, name) if Analysis::DependencyRecorder.active?
        scope.declared_class?(name) ? name : nil
      end

      def rbs_name(name)
        resolver = @state[:resolver]
        return nil if resolver.nil?

        declared = resolver.resolve(::RBS::TypeName.parse("::#{name}"), context: nil)
        return nil if declared.nil?

        declared.to_s.delete_prefix("::")
      end

      # One reading per declaration holding the member the annotation is written on: `{ nesting:, type_params:,
      # use_map: }`. The member is a `def`, an `attr_*`, an overloading `...` member or an `alias` (whose `defs` are the
      # aliased method's). When no declaration holds it, the owner's name stands in, read both nested and compact,
      # so a name the two read differently is not taken.
      def readings_of_member
        @readings_of_member ||= begin
          owners = @method_def.defs.flat_map { |d| [d.defined_in, d.implemented_in] }.compact.uniq
          params = method_type_params
          readings = annotated_members.flat_map { |member| declared_readings(owners, member, params) }.uniq
          readings.empty? ? fallback_readings(owners.first, params) : readings
        end
      end

      def annotated_members
        [*@method_def.defs.map(&:member), alias_member].compact.uniq(&:object_id).select do |member|
          member.respond_to?(:annotations) && member.annotations.any? { |a| a.equal?(@annotation) }
        end
      end

      def method_type_params
        @method_def.defs.flat_map { |d| d.type.respond_to?(:type_params) ? d.type.type_params.map(&:name) : [] }
      end

      def alias_member
        @method_def.respond_to?(:alias_member) ? @method_def.alias_member : nil
      end

      def declared_readings(owners, member, method_params)
        owners.flat_map do |owner|
          declaration_contexts(owner).filter_map do |nesting, decl|
            next unless decl.members.any? { |m| m.equal?(member) }

            { nesting: nesting, type_params: method_params + decl.type_params.map(&:name), use_map: use_map_of(decl) }
          end
        end
      end

      def fallback_readings(owner, method_params)
        return [{ nesting: [], type_params: method_params, use_map: nil }] if owner.nil?

        path = [*owner.namespace.path, owner.name].map(&:to_s)
        nested = (1..path.size).map { |size| path.first(size).join("::") }.reverse
        [nested, [nested.first]].uniq.map { |nesting| { nesting: nesting, type_params: method_params, use_map: nil } }
      end

      # `[nesting, declaration]` for each declaration of the class, module or interface `type_name`; empty for an
      # unknown name and when the environment did not build.
      def declaration_contexts(type_name)
        env = @state[:env]
        entry = env && (env.class_decls[type_name] || env.interface_decls[type_name])
        entry ? self.class.contexts_and_declarations(entry) : []
      end

      # The `use` clauses of the file that holds `decl`, as RBS applies them before the lexical lookup, or nil when the
      # file has none. Memoised per file on the loader.
      def use_map_of(decl)
        location = decl.location
        return nil if location.nil?

        file = location.buffer.name.to_s

        maps = (@state[:use_maps] ||= {})
        maps.fetch(file) { maps[file] = build_use_map(file) }
      end

      def build_use_map(file)
        clauses = directives_of(file).grep(::RBS::AST::Directives::Use).flat_map(&:clauses)
        return nil if clauses.empty?

        map = ::RBS::Environment::UseMap.new(table: use_table)
        clauses.each { |clause| map.build_map(clause) }
        map
      rescue ::KeyError
        # A wildcard clause (`use Foo::*`) over a namespace nothing declares: RBS rejects the file too.
        nil
      end

      def directives_of(file)
        env = @state[:env]
        if env.respond_to?(:sources)
          source = env.sources.find { |s| s.respond_to?(:directives) && s.buffer.name.to_s == file }
          source ? source.directives : []
        elsif env.respond_to?(:signatures)
          env.signatures.each { |buffer, (directives, _)| return directives if buffer.name.to_s == file }
          []
        else
          []
        end
      end

      def use_table
        @state[:use_table] ||= begin
          env = @state[:env]
          table = ::RBS::Environment::UseMap::Table.new
          [env.class_decls, env.class_alias_decls, env.type_alias_decls, env.interface_decls].each do |decls|
            table.known_types.merge(decls.keys)
          end
          table.compute_children
        end
      end
    end
  end
end
