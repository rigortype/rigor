# frozen_string_literal: true

module Rigor
  module Plugin
    class RbsInline < Base
      module Readers
        # #3796 — the `rbs-inline` gem's synthesized parameter list drops parameters Ruby still takes, so a correct
        # call reports `call.wrong-arity` (`def post(x, y = 1, z)` synthesizes `(untyped x, ?untyped y)`).
        #
        # Upstream's `Members::RubyDef#method_overloads` reads only `requireds`, `optionals`, `rest` and
        # `keywords` off Prism's `ParametersNode`, and sets `trailing_positionals: []`. So a parameter after an
        # optional or a splat one (`posts`) is lost, and so is a destructuring parameter (`(a, b)`, a
        # `MultiTargetNode`, which the gem skips). A `(...)` forwarding def is lost entirely. This module repairs
        # only the synthesized overloads, the ones the gem built from the `def` because the author wrote no method
        # type; a method type the author wrote (`#:` or `# @rbs (…) -> T`) is the author's claim and is left whole.
        #
        # The repair is fail-open in the direction that matters: a post-required parameter is completed as a
        # trailing positional (its `# @rbs` type when one is written, `untyped` otherwise), and a shape the gem
        # cannot express degrades to `(?) -> R`, the untyped parameter list the built-in reader renders for the
        # same shapes (ADR-141 WD3 guard 3). Neither can produce an arity narrower than Ruby's.
        #
        # The repair attaches to each member instance with `extend`, so the gem's classes are not changed.
        module SynthesizedParameters
          # Attached to a synthesized `RubyDef`; its `super` is upstream's `method_overloads`.
          module Overloads
            def method_overloads(default_type)
              overloads = super
              return overloads if annotated_method_types

              params = node.parameters
              return overloads if params.nil?

              if SynthesizedParameters.unrepresentable?(params)
                overloads.map { |overload| SynthesizedParameters.untyped_overload(overload) }
              elsif params.posts.any?
                overloads.map { |overload| SynthesizedParameters.complete_trailing(overload, params.posts, self, default_type) }
              else
                overloads
              end
            end
          end

          class << self
            # Extends every synthesized `RubyDef` in `decls` (nested declarations included), in place. Called after
            # the `@extrbs` pass so the members it rewrites are the ones the writer renders.
            def apply!(decls)
              each_ruby_def(decls) { |member| member.extend(Overloads) }
              nil
            end

            # A shape upstream cannot write with the right arity: a destructuring parameter among the positionals, or
            # `(...)`.
            def unrepresentable?(params)
              params.keyword_rest.is_a?(::Prism::ForwardingParameterNode) ||
                (params.requireds + params.posts).any? { |param| !param.is_a?(::Prism::RequiredParameterNode) }
            end

            def untyped_overload(overload)
              method_type = overload.method_type
              function = ::RBS::Types::UntypedFunction.new(return_type: method_type.type.return_type)
              ::RBS::AST::Members::MethodDefinition::Overload.new(
                annotations: overload.annotations, method_type: method_type.update(type: function, block: nil)
              )
            end

            def complete_trailing(overload, posts, member, default_type)
              method_type = overload.method_type
              function = method_type.type
              trailing = posts.map do |param|
                ::RBS::Types::Function::Param.new(
                  name: param.name,
                  type: member.var_type_hash[param.name] || default_type,
                  location: nil
                )
              end
              ::RBS::AST::Members::MethodDefinition::Overload.new(
                annotations: overload.annotations,
                method_type: method_type.update(type: function.update(trailing_positionals: trailing))
              )
            end

            private

            def each_ruby_def(nodes, &block)
              nodes.each do |node|
                block.call(node) if node.is_a?(::RBS::Inline::AST::Members::RubyDef)
                each_ruby_def(node.members, &block) if node.respond_to?(:members) && node.members.is_a?(Array)
              end
            end
          end
        end
      end
    end
  end
end
