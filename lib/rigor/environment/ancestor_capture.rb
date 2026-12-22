# frozen_string_literal: true

require "rbs"

module Rigor
  class Environment
    # Issue #4081 — `RBS::DefinitionBuilder` substitutes an ancestor's type arguments into an inherited overload
    # without renaming the variables the overload declares, so the class's `U` and the method's `U` become one:
    # `Enumerable#group_by: [U] () { (Elem) -> U } -> Hash[U, Array[Elem]]` on `class H[T, U] < Hash[T, U]` is built
    # as `[U] () { ([T, U]) -> U } -> Hash[U, Array[[T, U]]]`, and the block's return then binds both.
    #
    # {.repair} answers the method with each captured variable renamed (`U` to `U_own`), rebuilt from the
    # declaration its member keeps (`TypeDef#member`) by substituting the ancestor arguments again. When that cannot
    # be done, every occurrence of the captured name reads `untyped`. A method with no capture is answered as is.
    #
    # An overload is captured when it holds a name it declares more often than its declaration does, since the
    # substitution only adds occurrences. That also sees a name an intermediate ancestor left behind: RBS does not
    # substitute a method's own names in a later step, so `Mid[A]`'s `A` stays in `Leaf[X] < Mid[X]`'s copy.
    class AncestorCapture
      def initialize(loader, env)
        @loader = loader
        @env = env
        @repaired = {}.compare_by_identity
      end

      # `definition_method` (an `RBS::Definition::Method`, or nil) as `class_name`'s `kind` side reads it, memoised
      # per method object. `kind` is `:instance` or `:singleton`.
      def repair(definition_method, class_name, method_name, kind)
        return definition_method if definition_method.nil?

        @repaired[definition_method] ||= rebuild(definition_method, class_name, method_name, kind)
      end

      # As {#repair}, for an interface member: it has no class ancestors, so a captured name reads `untyped`.
      # Unmemoised, since the loader builds an interface's definition afresh on each call.
      def repair_interface(definition_method)
        return definition_method if definition_method.nil?

        rebuild(definition_method, nil, nil, :interface)
      end

      private

      def rebuild(method, class_name, method_name, kind)
        return method if method.defs.all? { |type_def| type_def.type.type_params.empty? }

        defs = method.defs.map do |type_def|
          repaired = repaired_type(method, type_def, class_name, method_name, kind)
          repaired ? type_def.update(type: repaired) : type_def
        end
        return method if defs.each_with_index.all? { |type_def, index| type_def.equal?(method.defs[index]) }

        method.update(defs: defs)
      end

      # The overload `type_def` holds with its captured names undone, or nil when it captured none.
      def repaired_type(method, type_def, class_name, method_name, kind)
        built = type_def.type
        return nil if built.type_params.empty?

        # `.new`'s overloads are `initialize`'s with the class's parameters added as the method's own, and
        # the builder renames a collision itself.
        return nil if method_name == :new && type_def.member.respond_to?(:name) && type_def.member.name == :initialize

        declared = declared_overload(method, type_def)
        return nil if declared.nil?

        captured = built.type_param_names.select { |name| occurrences(built, name) > occurrences(declared, name) }
        return nil if captured.empty?

        args = ancestor_args(class_name, kind, type_def.defined_in)
        params = args && declaring_param_names(type_def.defined_in, type_def.member)
        params && params.size == args.size ? resubstitute(declared, params, args, captured) : erase(built, captured)
      end

      # The overload as its member declares it, before any substitution, or nil when it cannot be found.
      def declared_overload(method, type_def)
        member = type_def.member
        return nil unless member.respond_to?(:overloads)

        siblings = method.defs.select { |d| d.member.equal?(member) }
        # Defensive: RBS builds one def per overload of a member, and no input found breaks that.
        return nil unless siblings.size == member.overloads.size

        member.overloads[siblings.index { |d| d.equal?(type_def) }].method_type
      end

      # The type arguments `class_name` passes `owner`, in the class's own variables, or nil when `owner` is not
      # one of its class or module ancestors, or is one with two different argument lists.
      def ancestor_args(class_name, kind, owner)
        return nil if kind == :interface

        definition = kind == :singleton ? @loader.singleton_definition(class_name) : @loader.instance_definition(class_name)
        return nil if definition.nil?

        found = definition.ancestors.ancestors.filter_map do |ancestor|
          ancestor.args if ancestor.respond_to?(:args) && ancestor.name == owner
        end
        found.uniq.size == 1 ? found.first : nil
      end

      # `declared` with the captured names renamed, then `params`, the parameters its declaration spells,
      # substituted by `args`.
      def resubstitute(declared, params, args, captured)
        taken = declared.type_param_names + params
        renames = captured.to_h do |name|
          fresh = :"#{name}_own"
          fresh = :"#{fresh}_" while taken.include?(fresh)
          [name, fresh]
        end
        rename(declared, renames).sub(::RBS::Substitution.build(params, args))
      end

      # The type parameter names `member` is written in, or nil when `owner` is not a class or module. A
      # reopening may spell them differently (`Enumerable[E]` / `Enumerable[Elem]`) and the ancestor arguments are
      # positional. Where the builder aligned a reopening's member to the first declaration's names, `member` is its
      # aligned copy, which no declaration holds, and the first declaration's names are the ones it reads.
      def declaring_param_names(owner, member)
        entry = @env.class_decls[owner]
        return nil if entry.nil?

        decls = entry.respond_to?(:each_decl) ? entry.each_decl : entry.decls.map(&:decl)
        decl = decls.find { |d| d.members.any? { |m| m.equal?(member) } }
        (decl || entry).type_params.map(&:name)
      end

      def rename(method_type, renames)
        substitution = ::RBS::Substitution.new
        renames.each { |from, to| substitution.add(from: from, to: ::RBS::Types::Variable.new(name: to, location: nil)) }
        new_names = method_type.type_param_names.map { |name| renames.fetch(name, name) }
        type_params = ::RBS::AST::TypeParam.rename(method_type.type_params, new_names: new_names)
        rewrite(method_type, substitution, type_params)
      end

      # `method_type` with every occurrence of the captured names read as `untyped`, the class's own included.
      def erase(method_type, captured)
        substitution = ::RBS::Substitution.new
        captured.each { |name| substitution.add(from: name, to: ::RBS::Types::Bases::Any.new(location: nil)) }
        rewrite(method_type, substitution, method_type.type_params.reject { |param| captured.include?(param.name) })
      end

      # `MethodType#sub` leaves the method's own names alone, so these substitutions apply to its parts.
      def rewrite(method_type, substitution, type_params)
        ::RBS::MethodType.new(type_params: type_params, type: method_type.type.sub(substitution),
                              block: method_type.block&.sub(substitution), location: method_type.location)
      end

      def occurrences(method_type, name)
        inside = method_type.each_type.sum { |type| occurrences_in(type, name) }
        method_type.type_params.sum(inside) do |param|
          bound = param.respond_to?(:upper_bound_type) ? param.upper_bound_type : param.upper_bound
          bound ? occurrences_in(bound, name) : 0
        end
      end

      def occurrences_in(type, name)
        own = type.is_a?(::RBS::Types::Variable) && type.name == name ? 1 : 0
        return own unless type.respond_to?(:each_type)

        type.each_type.sum(own) { |child| occurrences_in(child, name) }
      end
    end
  end
end
