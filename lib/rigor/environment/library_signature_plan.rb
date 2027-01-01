# frozen_string_literal: true

require "rbs"
require_relative "deferred_signature_plan"
require_relative "gated_signature_plan"

module Rigor
  class Environment
    # Issue #4510 — what an `rbs collection` gem's or a bundled gem's signature file loads as where it declares a
    # method the `rbs` gem's own core or stdlib signatures declare on the same class.
    #
    # rbs 4.4 added `alias rfc3339 xmlschema` to `stdlib/time`, which the collection's activesupport declares too,
    # and 4.3 added `IPAddr#as_json`. Either pair made `RBS::DefinitionBuilder` raise
    # `DuplicatedMethodDefinitionError`, and every call on a `Time` read `Dynamic[top]`.
    #
    # The member rule is {DeferredSignaturePlan}'s: a plain `def` becomes an overload continuation, so the gem's
    # overloads come first and the rbs gem's stay as the fallback. An alias, an attribute or one side of a
    # `def self?.m` cannot be continued and stands down. Only methods are planned. A file of the project's own
    # `sig/` never is: that duplicate is the project's to settle, and the run reports it.
    #
    # Rigor's own `data/` signatures do not count as the other side. {VendoredSignaturePlan} and
    # {GatedSignaturePlan} already stand those down to the gem's.
    class LibrarySignaturePlan
      BUNDLED_ROOT = File.join(File.expand_path("../../../data", __dir__), "").freeze
      private_constant :BUNDLED_ROOT

      # @param env — the environment the gem files are added to.
      # @param files — every signature file being added with them, none of which counts as the rbs gem's.
      def initialize(env, files)
        @env = env
        @files = files
        @keys = {}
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
        taken = taken_keys(name)
        members = decl.members.filter_map do |member|
          if GatedSignaturePlan.type_declaration?(member)
            plan_type(member, GatedSignaturePlan.qualify(name, member.name))
          elsif taken.empty?
            member
          else
            DeferredSignaturePlan.composed(member, taken) || GatedSignaturePlan.untaken(member, taken)
          end
        end
        return decl if DeferredSignaturePlan.same?(members, decl.members)

        GatedSignaturePlan.rebuild(decl, members: members)
      end

      # The `[method, kind]` keys the rbs gem's signatures declare on `name`.
      def taken_keys(name)
        @keys[name] ||= GatedSignaturePlan.declared_keys(
          GatedSignaturePlan.other_declarations(@env, name).select { |other| from_rbs?(other) }
        )
      end

      def from_rbs?(decl)
        file = RbsLoader.declaration_buffer_name(decl)
        !file.nil? && !@files.include?(file) && !file.start_with?(BUNDLED_ROOT)
      end
    end
  end
end
