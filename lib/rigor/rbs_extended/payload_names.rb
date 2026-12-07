# frozen_string_literal: true

require "rbs"

module Rigor
  module RbsExtended
    # Issue #3795 — resolves a class name a `rigor:v1:` payload spells (`non-empty-array[Inner]`, `x is Inner`,
    # `App[json::value, Inner]`) where RBS resolves the signature beside it: through the lexical context of the
    # declaration that holds the annotated member. Inside `module Outer; class User`, `Inner` is `Outer::User::Inner`,
    # then `Outer::Inner`, then `::Inner`; inside a compact `class Outer::User` it is `Outer::User::Inner`, then
    # `::Inner`, as for the `@rbs` line and as in Ruby.
    #
    # The answer is a name RBS knows, or `nil`, and a `nil` makes the payload unresolved
    # (`dynamic.rbs-extended.unresolved`): a name nothing declares, a name that is one of the member's or the
    # declaration's type parameters, a member Rigor cannot find in a declaration, and a member declared in several
    # places whose contexts read the name differently. It never guesses one of two readings.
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

      def initialize(state, method_def, annotation)
        @state = state
        @method_def = method_def
        @annotation = annotation
        @answers = {}
      end

      # @param name — a class name as the payload spells it (`Inner`, `Outer::Inner`, `::Inner`).
      # @return the absolute name without its leading `::`, or `nil` when it does not resolve to exactly one class.
      def resolve(name)
        @answers.fetch(name) { @answers[name] = compute(name) }
      end

      # `[inner_context, decl]` for each declaration of `entry`, across the supported RBS range. RBS 4.x stores the
      # context a declaration appears in (`context_decls`), so the body's context appends the entry's name, as
      # `RBS::Environment#insert_rbs_decl` does. RBS 3.x's `MultiEntry::D#context` already includes the declaration,
      # and a single entry (an interface) carries its context beside its one declaration.
      def self.contexts_and_declarations(entry)
        if entry.respond_to?(:context_decls)
          entry.context_decls.map { |context, decl| [[context, entry.name], decl] }
        elsif entry.respond_to?(:decls)
          entry.decls.map { |d| [d.context, d.decl] }
        elsif entry.respond_to?(:context) && entry.respond_to?(:decl)
          [[[entry.context, entry.name], entry.decl]]
        else
          []
        end
      end

      private

      # `[context, declaration]` for each declaration of the class, module or interface `type_name`; empty for an
      # unknown name and when the environment did not build.
      def declaration_contexts(type_name)
        env = @state[:env]
        entry = env && (env.class_decls[type_name] || env.interface_decls[type_name])
        entry ? self.class.contexts_and_declarations(entry) : []
      end

      def compute(name)
        type_name = parse(name)
        return nil if type_name.nil?

        declarations = declarations_of_member
        return nil if declarations.empty?
        return nil if !type_name.absolute? && type_name.namespace.empty? &&
                      declarations.any? { |_, type_params| type_params.include?(type_name.name) }

        resolver = @state[:resolver]
        readings = declarations.map { |context, _| resolver.resolve(type_name, context: context) }.uniq
        return nil unless readings.size == 1 && readings.first

        readings.first.to_s.delete_prefix("::")
      rescue ::RBS::BaseError, ::RuntimeError
        # The resolver raises a bare `RuntimeError` on a context it cannot normalise; either is "no reading".
        nil
      end

      def parse(name)
        type_name = ::RBS::TypeName.parse(name)
        type_name.class? ? type_name : nil
      rescue ::StandardError
        nil
      end

      # `[context, type_param_names]` for every declaration holding the member the annotation is written on, where
      # `context` is the RBS resolver context a type inside that declaration's body is resolved in.
      def declarations_of_member
        @declarations_of_member ||= @method_def.defs.flat_map do |type_def|
          member = type_def.member
          next [] unless member.respond_to?(:annotations) && member.annotations.any? { |a| a.equal?(@annotation) }

          method_params = type_def.type.respond_to?(:type_params) ? type_def.type.type_params.map(&:name) : []
          declaration_contexts(type_def.defined_in).filter_map do |context, decl|
            next unless decl.members.any? { |m| m.equal?(member) }

            [context, method_params + decl.type_params.map(&:name)]
          end
        end.uniq
      end
    end
  end
end
