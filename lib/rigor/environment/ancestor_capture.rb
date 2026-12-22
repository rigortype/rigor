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
    # declaration its member keeps (`TypeDef#member`) by substituting the declaring module's parameters again. Where
    # the arguments for those parameters cannot be read back, the parameters read `untyped`. A method with no capture
    # is answered as is. Singleton methods are answered as built, `.new` included: an inherited `initialize` can still
    # read there with its variable captured.
    #
    # An overload is captured when it holds a name it declares more often than its declaration does, since the
    # substitution only adds occurrences. That also sees a name an intermediate ancestor left behind: RBS does not
    # substitute a method's own names in a later step, so `Mid[A]`'s `A` stays in `Leaf[X] < Mid[X]`'s copy.
    class AncestorCapture
      def initialize(loader, env, ancestor_builder)
        @loader = loader
        @env = env
        @ancestor_builder = ancestor_builder
        @repaired = {}.compare_by_identity
      end

      # `definition_method` (an `RBS::Definition::Method`, or nil) as `class_name`'s instance side reads it, memoised
      # per method object.
      def repair(definition_method, class_name)
        return definition_method if definition_method.nil?

        @repaired[definition_method] ||= rebuild(definition_method, class_name)
      end

      # As {#repair}, for an interface member: it has no class ancestors to read arguments from. Unmemoised, since
      # the loader builds an interface's definition afresh on each call.
      def repair_interface(definition_method)
        return definition_method if definition_method.nil?

        rebuild(definition_method, nil)
      end

      private

      def rebuild(method, class_name)
        return method if method.defs.all? { |type_def| type_def.type.type_params.empty? }

        # An `alias` keeps the original's members but says it was declared where the alias is.
        original = method
        original = original.alias_of while original.alias_of
        defs = method.defs.map do |type_def|
          repaired = repaired_type(method, original, type_def, class_name)
          repaired ? type_def.update(type: repaired) : type_def
        end
        return method if defs.each_with_index.all? { |type_def, index| type_def.equal?(method.defs[index]) }

        method.update(defs: defs)
      end

      # The overload `type_def` holds with its captured names undone, or nil when it captured none.
      def repaired_type(method, original, type_def, class_name)
        built = type_def.type
        return nil if built.type_params.empty?

        declared = declared_overload(method, type_def)
        captured = built.type_param_names.select { |name| occurrences(built, name) > occurrences(declared, name) }
        return nil if captured.empty?

        # The module the member is written in. A `...` overload added on top of an alias is not one of the
        # original's, and names its own.
        written = original.defs.find { |d| d.member.equal?(type_def.member) }
        owner = (written || type_def).defined_in
        resubstitute(declared, owner_param_names(owner), class_name && ancestor_args(class_name, owner), captured)
      end

      # The overload as its member declares it, before any substitution. A module mixed in twice adds a `...`
      # member's overloads twice, one whole run after the other.
      def declared_overload(method, type_def)
        member = type_def.member
        index = method.defs.select { |d| d.member.equal?(member) }.index { |d| d.equal?(type_def) }
        member.overloads[index % member.overloads.size].method_type
      end

      # The type arguments `class_name` passes `owner`, in the class's own variables, or nil when they cannot be
      # read: `owner` is not reached, or is reached with two different argument lists. A class or module ancestor
      # answers for itself; an interface mixed into one, or a module's self type, is read through it.
      def ancestor_args(class_name, owner)
        ancestors = @loader.instance_definition(class_name).ancestors.ancestors
        found = argument_lists(ancestors, owner)
        found = argument_lists(ancestors.flat_map { |ancestor| indirect_ancestors(ancestor) }, owner) if found.empty?
        found.size == 1 ? found.first : nil
      end

      def argument_lists(ancestors, owner)
        ancestors.filter_map { |ancestor| ancestor.args if ancestor.name == owner }.uniq
      end

      # What the interfaces `ancestor` includes and its self types pass their own ancestors, in the arguments
      # `ancestor` is read with.
      def indirect_ancestors(ancestor)
        one = @ancestor_builder.one_instance_ancestors(ancestor.name)
        mixed = [*one.self_types, *one.included_interfaces]
        return mixed if mixed.empty?

        substitution = ::RBS::Substitution.build(owner_param_names(ancestor.name), ancestor.args)
        mixed.flat_map do |mixin|
          chain = if mixin.name.interface?
                    @ancestor_builder.interface_ancestors(mixin.name)
                  else
                    @ancestor_builder.instance_ancestors(mixin.name)
                  end
          chain.apply(mixin.args.map { |arg| arg.sub(substitution) }, env: @env, location: nil)
        end
      end

      # `declared` with the names that collide renamed, then `params`, the parameters its declaration spells,
      # substituted by `args`, or by `untyped` without them. A name collides when the overload captured it, or when
      # `args` mention it, so the substitution cannot capture it again.
      def resubstitute(declared, params, args, captured)
        args ||= params.map { ::RBS::Types::Bases::Any.new(location: nil) }
        free = args.each_with_object(Set.new) { |arg, names| arg.free_variables(names) }.to_a
        own = declared.type_param_names
        taken = own + params + free
        renames = (captured | (own & free)).to_h do |name|
          fresh = :"#{name}_own"
          fresh = :"#{fresh}_" while taken.include?(fresh)
          [name, fresh]
        end
        rename(declared, renames).sub(::RBS::Substitution.build(params, args))
      end

      # `owner`'s type parameter names. The builder aligns a reopening that spells them differently
      # (`Enumerable[E]` / `Enumerable[Elem]`) to the first declaration's names, the member it keeps included, so
      # these are the names the declared overload reads.
      def owner_param_names(owner)
        entry = owner.interface? ? @env.interface_decls[owner].decl : @env.class_decls[owner]
        entry.type_params.map(&:name)
      end

      def rename(method_type, renames)
        substitution = ::RBS::Substitution.new
        renames.each { |from, to| substitution.add(from: from, to: ::RBS::Types::Variable.new(name: to, location: nil)) }
        new_names = method_type.type_param_names.map { |name| renames.fetch(name, name) }
        # `MethodType#sub` leaves the method's own names alone, so the substitution applies to its parts.
        ::RBS::MethodType.new(type_params: ::RBS::AST::TypeParam.rename(method_type.type_params, new_names: new_names),
                              type: method_type.type.sub(substitution),
                              block: method_type.block&.sub(substitution), location: method_type.location)
      end

      def occurrences(method_type, name)
        inside = method_type.each_type.sum { |type| occurrences_in(type, name) }
        method_type.type_params.sum(inside) do |param|
          upper = param.respond_to?(:upper_bound_type) ? param.upper_bound_type : param.upper_bound
          lower = param.lower_bound_type if param.respond_to?(:lower_bound_type)
          [upper, lower].compact.sum { |bound| occurrences_in(bound, name) }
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
