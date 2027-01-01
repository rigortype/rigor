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

      # @param env — the environment before any signature file of the project or its gems is added.
      def initialize(env)
        @env = env
        @others = {}
      end

      # `decls`, or itself where no member collides.
      def plan(decls, namespace = nil)
        planned = decls.map do |decl|
          next decl unless GatedSignaturePlan.type_declaration?(decl)

          plan_type(decl, GatedSignaturePlan.qualify(namespace, decl.name))
        end
        DeferredSignaturePlan.same?(planned, decls) ? decls : planned
      end

      private

      def plan_type(decl, name)
        taken = GatedSignaturePlan.declared_keys(others(name))
        members = decl.members.flat_map do |member|
          if GatedSignaturePlan.type_declaration?(member)
            [plan_type(member, GatedSignaturePlan.qualify(name, member.name))]
          else
            plan_member(member, taken, decl, name)
          end
        end
        return decl if DeferredSignaturePlan.same?(members, decl.members)

        GatedSignaturePlan.rebuild(decl, members: members)
      end

      def plan_member(member, taken, decl, name)
        keys = RbsLoader.member_method_keys(member)
        return [member] if keys.none? { |key| taken.include?(key) }

        keys.filter_map do |key|
          next GatedSignaturePlan.untaken(member, taken) unless taken.include?(key)
          next if member.is_a?(Members::Alias) && same_alias?(member, name)

          continuation(member, key, overloads(member, key, decl, taken))
        end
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
          location: member.location, comment: member.comment, overloading: true,
          visibility: member.is_a?(Members::Alias) ? nil : member.visibility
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
