# frozen_string_literal: true

require "rbs"
require_relative "deferred_signature_plan"
require_relative "gated_signature_plan"

module Rigor
  class Environment
    # Issue #4510 — what an `rbs collection` gem's or a bundled gem's signature file loads as where it declares a
    # method that core, the stdlib or Rigor's core overlay declares on the same class.
    #
    # rbs 4.4 added `alias rfc3339 xmlschema` to `stdlib/time`, which the collection's activesupport declares too,
    # and 4.3 added `IPAddr#as_json`. Either pair made `RBS::DefinitionBuilder` raise
    # `DuplicatedMethodDefinitionError`, and every call on a `Time` read `Dynamic[top]`.
    #
    # A colliding member becomes an overload continuation (`def m: <the gem's overloads> | ...`), so the gem's
    # overloads come first and the other declaration's stay as the fallback. Dropping the gem's would report a
    # correct call wherever the gem accepts more. RBS continues only a one-sided `def`, so the other forms are
    # rewritten as one: an attribute as its reader and writer, a `def self?.m` as its two sides, and an alias as its
    # target's overloads where the same declaration holds the target. An alias of any other target takes any call and
    # answers `untyped`, except that one both sides spell the same is left out.
    #
    # Only methods are planned. A file of the project's own `sig/` never is: that duplicate is the project's to
    # settle, and the run reports it. `data/vendored_gem_sigs/` does not count as the other side, because
    # {VendoredSignaturePlan} and {GatedSignaturePlan} stand its members down to the gem's.
    class LibrarySignaturePlan
      VENDORED_ROOT = File.join(File.expand_path("../../../data/vendored_gem_sigs", __dir__), "").freeze
      private_constant :VENDORED_ROOT

      ANY_CALL = "(*untyped, **untyped) ?{ (*untyped) -> untyped } -> untyped"
      private_constant :ANY_CALL

      Members = ::RBS::AST::Members
      private_constant :Members

      # `files` (`{file => [buffer, directives, decls]}`) planned against `env`, which holds no signature file of the
      # project or its gems yet: the sources holding only the continuations, and `files` without what those took.
      #
      # The continuations load ahead of every other file, because RBS puts the last one's overloads first and the
      # project's own `def m: ... | ...` has to outrank a gem's wherever the gem's directory sorts. The rest of a gem's
      # file keeps its place, which decides whose file is quarantined on a duplicate declaration. A gem's own
      # `| ...` of a method the other side declares moves with them.
      #
      # @param library — the gems' files, each outranked by the ones after it.
      # @param behind — the files among them that stand down whole where a class has another arity elsewhere
      #   (`RbsLoader.add_deferred_signatures`). One that will is not split, or its continuations would load alone.
      def self.split(env, files, library, behind)
        plan = new(env)
        arities = behind.empty? ? {} : declared_arities(files.except(*behind))
        ahead = []
        rest = files.dup
        library.each do |file|
          buffer, directives, decls = files[file]
          next if behind.include?(file) && stands_down?(env, decls, arities)

          continued, left = plan.split_decls(decls)
          rest[file] = [buffer, directives, left]
          next if continued.empty?

          ahead << [::RBS::Buffer.new(name: buffer.name, content: buffer.content), directives, continued]
        end
        [ahead, rest]
      end

      def self.declared_arities(files)
        files.each_value.with_object({}) do |(_buffer, _directives, decls), arities|
          RbsLoader.each_declared_class(decls) { |name, arity| arities[name] ||= arity }
        end
      end
      private_class_method :declared_arities

      def self.stands_down?(env, decls, arities)
        return true if RbsLoader.generic_arity_conflict(env, decls)

        RbsLoader.each_declared_class(decls) { |name, arity| return true if arities.fetch(name, arity) != arity }
        false
      end
      private_class_method :stands_down?

      def initialize(env)
        @env = env
        @others = {}
      end

      # `[continuations, rest]`: the types of `decls` that declare a colliding method, holding those alone, and `decls`
      # without them.
      def split_decls(decls, namespace = nil)
        continued = []
        rest = decls.map do |decl|
          next decl unless splittable?(decl, namespace)

          ahead, left = split_type(decl, GatedSignaturePlan.qualify(namespace, decl.name))
          continued << ahead if ahead
          left
        end
        [continued, rest]
      end

      private

      # A `class ::Time` inside `module Foo` is not split: its continuation would need the `module Foo` around it, and
      # so decide the kind of a type the project may declare as a class.
      def splittable?(decl, namespace)
        GatedSignaturePlan.type_declaration?(decl) && (namespace.nil? || !decl.name.absolute?)
      end

      def split_type(decl, name)
        taken = GatedSignaturePlan.declared_keys(others(name))
        nested, rest = split_decls(decl.members, name)
        continued = []
        rest = rest.filter_map do |member|
          ahead, left = split_member(member, taken, decl, name)
          continued.concat(ahead)
          left
        end
        return [nil, decl] if nested.empty? && DeferredSignaturePlan.same?(rest, decl.members)

        ahead = [*continued, *nested]
        [(GatedSignaturePlan.rebuild(decl, members: ahead, drop_super_class: true) unless ahead.empty?),
         GatedSignaturePlan.rebuild(decl, members: rest)]
      end

      # `[continuations, what is left of the member or nil]`.
      def split_member(member, taken, decl, name)
        return [[member], nil] if continues?(member, taken)

        keys = RbsLoader.member_method_keys(member).select { |key| taken.include?(key) }
        return [[], member] if keys.empty?
        return [[], nil] if member.is_a?(Members::Alias) && same_alias?(member, name)

        [keys.map { |key| continuation(member, key, overloads(member, key, decl, taken)) },
         GatedSignaturePlan.untaken(member, taken)]
      end

      def continues?(member, taken)
        member.is_a?(Members::MethodDefinition) && member.overloading? && taken.include?([member.name, member.kind])
      end

      def others(name)
        @others[name] ||= GatedSignaturePlan.other_declarations(@env, name).reject do |other|
          RbsLoader.declaration_buffer_name(other).to_s.start_with?(VENDORED_ROOT)
        end
      end

      def same_alias?(member, name)
        others(name).any? do |other|
          other.members.any? do |candidate|
            candidate.is_a?(Members::Alias) && candidate.kind == member.kind &&
              candidate.new_name == member.new_name && candidate.old_name == member.old_name
          end
        end
      end

      def continuation(member, (method_name, kind), overloads)
        Members::MethodDefinition.new(
          name: method_name, kind: kind, overloads: overloads, annotations: member.annotations,
          location: member.location, comment: member.comment, overloading: true, visibility: nil
        )
      end

      def overloads(member, key, decl, taken, seen = Set.new)
        case member
        when Members::MethodDefinition then member.overloads
        when Members::Alias then alias_overloads(member, key, decl, taken, seen)
        else [overload(attribute_type(member, key.first))]
        end
      end

      # A target that is itself continued has overloads this declaration does not hold, so the call-anything
      # overload follows the ones it does.
      def alias_overloads(member, (_, kind), decl, taken, seen)
        target_key = [member.old_name, kind]
        target = seen.add?(target_key) && decl.members.find do |candidate|
          RbsLoader.member_method_keys(candidate).include?(target_key)
        end
        return [any_call] unless target

        held = overloads(target, target_key, decl, taken, seen)
        taken.include?(target_key) ? [*held, any_call] : held
      end

      def attribute_type(member, method_name)
        positionals = []
        if method_name.to_s.end_with?("=")
          positionals << ::RBS::Types::Function::Param.new(name: member.name, type: member.type)
        end
        function = ::RBS::Types::Function.empty(member.type).update(required_positionals: positionals)
        ::RBS::MethodType.new(type_params: [], type: function, block: nil, location: nil)
      end

      def any_call
        overload(::RBS::Parser.parse_method_type(ANY_CALL))
      end

      def overload(method_type)
        Members::MethodDefinition::Overload.new(annotations: [], method_type: method_type)
      end
    end
  end
end
