# frozen_string_literal: true

require "rbs"

module Rigor
  class Environment
    # Issue #4511 — the half of {DeferredSignaturePlan} that needs the whole build: a method of a bundled signature
    # file whose precise return class Rigor does not declare itself. `String#html_safe` returns an
    # `ActiveSupport::SafeBuffer`; naming that class where nothing declares it fails the definition build of `String`,
    # and declaring it in a bundled file would report every `SafeBuffer` method the file leaves out. So the files say
    # `-> String`, and {.apply} rewrites the return to the precise class where the build declares it.
    #
    # It reads the RESOLVED environment, after every quarantine: a declaration in a file the build dropped does not
    # count, one from a plugin loaded after the bundled file does, and a superclass is the class RBS resolved it to. A
    # class Rigor stubs because a project signature names it has no superclass, so it does not count either.
    #
    # The class counts only when it is a non-generic class whose superclasses lead to the written return. A module, a
    # class alias, or a declaration that reopens it without the superclass leaves the written return, since a caller
    # would lose the `String` methods it has.
    module DeclaredReturnPlan
      # `[class, method, precise return]`, for an instance method both files below declare.
      RETURNS = Ractor.make_shareable([["::String", :html_safe, "::ActiveSupport::SafeBuffer"]])

      # The files it rewrites: the overlay and its plugin twin. Another source's own `html_safe` stands as written.
      FILES = Ractor.make_shareable(
        %w[
          data/gem_overlay/activesupport/core_ext.rbs
          plugins/rigor-activesupport-core-ext/sig/active_support/core_ext.rbs
        ].map { |path| File.expand_path("../../../#{path}", __dir__) }
      )

      module_function

      # Rewrites the members of `resolved`, and of `env` because the stub pass resolves that one again.
      #
      # @param env — the unresolved environment the build resolved into `resolved`.
      def apply(env, resolved)
        RETURNS.each do |class_name, method_name, precise|
          next unless bundled_declarations(resolved, class_name).any?
          next unless subclass?(resolved, precise, class_name)

          [env, resolved].each do |target|
            bundled_declarations(target, class_name).each { |decl| rewrite(decl, class_name, method_name, precise) }
          end
        end
      end

      def bundled_declarations(env, class_name)
        declarations(env, class_name).select { |decl| bundled?(RbsLoader.declaration_buffer_name(decl)) }
      end

      # Compared by real path, as a plugin reached through a symlink keeps the spelling it was configured with.
      def bundled?(buffer_name)
        return false if buffer_name.nil? || !buffer_name.end_with?("/core_ext.rbs")

        FILES.include?(buffer_name) || FILES.include?(File.realpath(buffer_name))
      rescue SystemCallError
        false
      end

      # Whether `env` declares `name` as a non-generic class that inherits from `ancestor`.
      def subclass?(env, name, ancestor)
        return false unless declarations(env, name).all? { |decl| decl.type_params.empty? }

        seen = Set.new
        while name && seen.add?(name)
          name = superclass(env, name)
          return true if name == ancestor
        end
        false
      end

      # The resolved name of the superclass `env` gives the class `name`, or nil for a module, an unknown name, a class
      # alias, and a class no declaration gives one.
      def superclass(env, name)
        decl = declarations(env, name).find { |d| d.is_a?(::RBS::AST::Declarations::Class) && d.super_class }
        decl && decl.super_class.name.to_s
      end

      def declarations(env, name)
        entry = env.class_decls[::RBS::TypeName.parse(name)]
        entry.nil? ? [] : RbsLoader.entry_declarations(entry)
      end

      def rewrite(decl, class_name, method_name, precise)
        decl.members.map! do |member|
          next member unless member.is_a?(::RBS::AST::Members::MethodDefinition) && member.instance?
          next member unless member.name == method_name

          member.update(overloads: member.overloads.map { |overload| returning(overload, class_name, precise) })
        end
      end

      # `overload` with `precise` in place of a return of `class_name`, written relative or absolute.
      def returning(overload, class_name, precise)
        method_type = overload.method_type
        written = method_type.type.return_type
        return overload unless written.is_a?(::RBS::Types::ClassInstance)
        return overload unless written.name.absolute!.to_s == class_name

        type = ::RBS::Types::ClassInstance.new(name: ::RBS::TypeName.parse(precise), args: [], location: nil)
        overload.update(method_type: method_type.update(type: method_type.type.with_return_type(type)))
      end
    end
  end
end
