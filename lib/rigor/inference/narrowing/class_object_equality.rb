# frozen_string_literal: true

require "prism"

require_relative "../../analysis/dependency_recorder"
require_relative "../../analysis/fact_store"
require_relative "../../reflection"
require_relative "../../type"
require_relative "case_miss_verdict"

module Rigor
  module Inference
    module Narrowing
      # Issue #4360 — the edge of `k == K` on which a local equals the class the constant `K` names, so is not `nil`.
      #
      # The type of the local stays, `nil` included; the edge records a flow fact, and only a rule about to report on
      # that `nil` reads it ({.withholds_nil?}). So the guard takes reports away and never adds one. Dropping the `nil`
      # would add some: `k.shout` is silent on `singleton(String)?` and reported on `singleton(String)`, and Ruby runs
      # it where a library, or a `const_set` whose name is computed, bound `String` to a class of its own. Whatever `K`
      # is bound to, it is a class object, and `nil` equals none.
      #
      # The local is the receiver, and `nil` must compare by identity ({.nil_identity?}). `K == k` runs a method of
      # `K`, which its class may define to accept `nil`.
      module ClassObjectEquality
        # Each selector with the methods that answer it.
        ANSWERING = {
          :== => %i[==].freeze, :!= => %i[!= ==].freeze, :equal? => %i[equal?].freeze, :eql? => %i[eql?].freeze
        }.freeze
        # What `nil` finds those methods on.
        NIL_OWNERS = %w[NilClass Object Kernel BasicObject].freeze
        PREDICATE = :equals_class_object
        private_constant :ANSWERING, :NIL_OWNERS, :PREDICATE

        module_function

        # @param node — a call node.
        # @param scope — the scope the call is read in.
        # @return the scope where the two are one object, or nil when `node` is no such guard or the local holds no
        #   `nil` beside something else.
        def equal_scope(node, scope)
          return nil unless ANSWERING.key?(node.name)

          local = node.receiver
          # Any other local has no `nil` to report, and needs no fact.
          return nil unless local.is_a?(Prism::LocalVariableReadNode) && nil_among?(scope.local(local.name))
          return nil unless class_constant?(node.arguments&.arguments&.first, scope)
          return nil unless nil_identity?(ANSWERING[node.name], scope)

          target = Analysis::FactStore::Target.local(local.name)
          scope.with_fact(Analysis::FactStore::Fact.new(bucket: :local_binding, target: target, predicate: PREDICATE,
                                                        payload: node.location.start_offset))
        end

        # Whether `node` reads a local that equals a class object there, whatever `nil` its type holds. The fact alone
        # does not say so: a block, `for` or `retry` that writes the local a value of the type it has is entered with
        # the fact standing. So the file's syntax must show no write since the guard
        # (`Analysis::CheckRules::ClassObjectFlow#settled_since?`).
        def withholds_nil?(node, scope, lexical_sites)
          return false unless node.is_a?(Prism::LocalVariableReadNode) && lexical_sites && !scope.fact_store.empty?

          scope.local_facts(node.name).any? do |fact|
            fact.predicate == PREDICATE && lexical_sites.class_object_flow.settled_since?(node, fact.payload)
          end
        end

        def nil_among?(type)
          type.is_a?(Type::Union) && type.members.any? do |member|
            (member.is_a?(Type::Constant) && member.value.nil?) ||
              (member.is_a?(Type::Nominal) && member.class_name == "NilClass")
          end
        end

        # Whether `node` is a constant that reads as a class object and whose last segment the project assigns nowhere,
        # which may leave it `nil` (`K = nil unless defined?(K)`).
        def class_constant?(node, scope)
          (node.is_a?(Prism::ConstantReadNode) || node.is_a?(Prism::ConstantPathNode)) &&
            !CaseMissVerdict.assigned_constant?(node.name.to_s, scope) &&
            scope.bound_constant_names("||=#{node.name}").empty? && scope.type_of(node).is_a?(Type::Singleton)
        end

        # Whether `nil` answers each of `selectors` by identity: neither {NIL_OWNERS} nor a module the project mixes
        # into one of them defines a selector in source, or has a method table the project rewrites beyond literal
        # names, and `NilClass` declares none in a signature.
        def nil_identity?(selectors, scope)
          names = NIL_OWNERS.flat_map { |owner| chain_names(owner, scope) }.uniq
          record_absence(names, selectors)
          buckets = names.map { |name| scope.parameter_envelopes_of(name) }
          return false if buckets.any? { |bucket| Scope::DiscoveryIndex.rewritten_surface?(bucket) }

          selectors.none? do |selector|
            buckets.any? { |bucket| bucket.key?([:instance, selector]) } ||
              signature_owner(selector, scope) == "NilClass"
          end
        end

        # ADR-46: a file that comes to define one of the methods must re-check this one. `Scope#parameter_envelopes_of`
        # records the classes and their marks, and no method, and an `alias` files no method of its class.
        def record_absence(names, selectors)
          return unless Analysis::DependencyRecorder.active?

          selectors.each do |selector|
            Analysis::DependencyRecorder.read_name(:global_census, "method_alias:#{selector}")
          end
          names.product(selectors) do |name, selector|
            Analysis::DependencyRecorder.read_missing(:method, "#{name}##{selector}")
          end
        end

        def chain_names(owner, scope)
          entries = Scope::ResolutionChain.for(scope, owner, :instance, :methods).entries
          entries.flat_map { |entry| entry.external? ? entry.candidates : [entry.name] }
        end

        def signature_owner(selector, scope)
          definition = Reflection.instance_method_definition("NilClass", selector, scope: scope)
          definition&.defined_in.to_s.delete_prefix("::")
        end

        private_class_method :nil_among?, :class_constant?, :nil_identity?, :record_absence,
                             :chain_names, :signature_owner
      end
    end
  end
end
