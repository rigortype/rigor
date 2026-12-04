# frozen_string_literal: true

module Rigor
  module Reflection
    module DefinitionAnswer
      # {DefinitionAnswer.for_constant}'s rules: when the binding the constant ladder found
      # ({ConstantBinding.resolve}) is the one Ruby reads, and when another constant may answer first.
      #
      # Ruby reads a constant in the lexical scopes, innermost first, then in the ancestors of the innermost one,
      # then at the top level. A binding found in a lexical scope stands unless a nearer scope may hold the name
      # by a call no table records. A binding found through an ancestor or at the top level sits behind the
      # ancestors, so it stands only where they are all known, or where no other constant of the name exists for
      # an unknown one to own.
      module Constants
        OPAQUE = Source::ParameterEnvelope::OPAQUE
        CONST_SET = %i[body_call const_set].freeze
        private_constant :OPAQUE, :CONST_SET

        module_function

        # The refusal reason for `binding`, or nil where it stands. `name` is the reference as written, unrooted;
        # `buffer` the path of the file it is written in.
        def refusal_reason(binding, name, scope:, sites:, buffer:)
          nesting = Reflection.lexical_nesting_chain(scope)
          return nil if nesting.empty?

          head, = name.split("::", 2)
          lexical = nesting.map { |entry| "#{entry}::#{name}" }
          return :site_unrecoverable if set_out_of_sight?(binding, head, lexical, nesting, scope, sites, buffer)
          return nil if lexical.include?(binding.name)

          behind_ancestors(binding, name, head, nesting, scope, sites)
        end

        # A binding the ladder found through an ancestor (`top` false) or at the top level.
        def behind_ancestors(binding, name, head, nesting, scope, sites)
          cref, = nesting
          top = binding.name == name
          chain = Scope::ResolutionChain.for(scope, cref, :instance, :constants)
          return :no_definer if top && rootless?(chain)
          # A path's tail found through an ancestor of its head: that chain is not read here.
          return :site_unrecoverable if !top && name.include?("::")
          return :rbs_site_unavailable if declared_ahead?(chain, binding, head, scope)

          :site_unrecoverable if open?(chain, cref, scope) && rival?(top ? head : binding.name, head, scope, sites)
        end

        # Whether an ancestor RBS knows, ahead of the binding's own on the chain, declares the name: Ruby reads
        # `File::Stat` for `Stat` in a subclass of `File`, whatever the project declares at the top level.
        def declared_ahead?(chain, binding, head, scope)
          owner = binding.name.delete_suffix("::#{head}")
          ahead = chain.entries.take_while { |entry| entry.name != owner }
          ahead.select(&:external?).flat_map(&:candidates).any? do |ancestor|
            Reflection.rbs_class_known?(ancestor, scope: scope) && rbs_constant?("#{ancestor}::#{head}", scope)
          end
        end

        def rbs_constant?(name, scope)
          environment = scope.environment
          environment.class_known?(name) || !environment.constant_for_name(name).nil?
        end

        # Whether a lexical scope nearer than the binding's, or an ancestor ahead of it, may hold the name by a
        # literal `const_set` or `autoload`. The census records neither as a write. Three reads say so: an opaque
        # envelope for the name beside a `const_set` body call, which a body of the scope leaves in any file; such
        # a call in a file that declares the scope; and one on any receiver in the buffer, which no table places.
        def set_out_of_sight?(binding, head, lexical, nesting, scope, sites, buffer)
          found = lexical.index(binding.name)
          nearer = found ? nesting[0...found] : nesting + ancestors_of(nesting, scope)
          return true if nearer.any? do |entry|
            const_set_in?(scope.parameter_envelopes_of(entry), head) || sites.dynamic_constant_of?(entry, head)
          end

          innermost, = lexical
          !buffer.nil? && binding.name != innermost && sites.dynamic_constant?(buffer, head)
        end

        def const_set_in?(bucket, head)
          bucket.key?(CONST_SET) && bucket[[:instance, head.to_sym]] == OPAQUE
        end

        def ancestors_of(nesting, scope)
          cref, = nesting
          Scope::ResolutionChain.for(scope, cref, :instance, :constants).entries.filter_map(&:name)
        end

        # Whether the chain ends at `BasicObject` without `Object`: a constant of the top level is `Object`'s,
        # which such a class does not reach.
        def rootless?(chain)
          chain.entries.any? { |entry| entry.external? && entry.superclass_edge && entry.candidates == ["BasicObject"] }
        end

        # Whether an ancestor no table names may stand on the chain: an order mark (a conditional `include`, a
        # mixin no name spells, a hook that mixes in), a cut, a superclass written as an expression or created by
        # a constant write, an entry that is a constant the project binds (`S = Base; class C < S`), or a mark on
        # the class object's chain ({.hooked?}).
        def open?(chain, cref, scope)
          return true if chain.truncated? || chain.unsettled? || chain.opaque_tail?(scope)
          return true if hooked?(cref, scope)

          chain.entries.any? do |entry|
            entry.external? && entry.candidates.any? do |spelling|
              scope.bound_constant_names(spelling).include?(spelling)
            end
          end
        end

        # Whether the class object's own chain is not a fact: an `extended` hook, or a class macro of an extended
        # module, may mix a module into the class, and its mark is filed on the singleton side.
        def hooked?(cref, scope)
          singleton = Scope::ResolutionChain.for(scope, cref, :singleton, :constants)
          singleton.truncated? || singleton.unsettled?
        end

        # Whether the project holds another constant an unknown ancestor could own under the reference's first
        # segment: a class or module a file declares, or a constant the census records a write of, under any name
        # but `standing`. A census spelling is kept as written, so any one of them counts.
        def rival?(standing, head, scope, sites)
          classes = sites.classes_named(head)
          written = scope.shadowing_constant_names(head) | scope.bound_constant_names(head)
          !((classes | written) - [standing]).empty?
        end

        private_class_method :behind_ancestors, :set_out_of_sight?, :const_set_in?, :ancestors_of, :rootless?, :open?,
                             :hooked?, :rival?, :declared_ahead?, :rbs_constant?
      end
    end
  end
end
