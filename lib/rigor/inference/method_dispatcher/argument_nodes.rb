# frozen_string_literal: true

require_relative "keyword_arguments"

module Rigor
  module Inference
    module MethodDispatcher
      # What a call's AST says about its argument types that the types alone cannot: shared by the RBS tier's
      # overload selection and the constructor folds, so the two readings of one call cannot drift.
      module ArgumentNodes
        module_function

        # Issue #1727 — whether `args`' last entry is the call's keyword hash (`f(a, k: 1)`), which the overload
        # selector then matches against an overload's keywords. Only the AST tells a keyword hash from a
        # braced positional one (`f(a, { k: 1 })`), so a dispatch without the call node, or one whose
        # arguments are not the node's own (a forwarded `...`, a `send` re-dispatch), answers false and keeps
        # reading every argument positionally.
        def keyword_hash_last?(call_node, args)
          return false if args.empty? || !call_node.respond_to?(:arguments)

          arguments = call_node.arguments&.arguments
          !arguments.nil? && arguments.size == args.size && arguments.last.is_a?(Prism::KeywordHashNode)
        end

        # Issue #3651 — `args` less a trailing keyword hash built only from `**` splats (`f(a, **opts)`) that no
        # overload of `method_definition` can take, as keywords or as one more positional. Such a hash passes
        # nothing when it is empty, so `[1, 2].each.sum(0.0, **opts)` reads `sum(0.0)` and not the first overload
        # the extra argument left standing. A call whose node's arguments are not `args`, or that passes a positional
        # splat, keeps them as given.
        def without_unaccepted_splat_keywords(method_definition, call_node, args)
          return args unless keyword_hash_last?(call_node, args)

          arguments = call_node.arguments.arguments
          return args unless arguments.last.elements.all?(Prism::AssocSplatNode)
          # A positional splat may expand to nothing, so the argument count the overloads are weighed against is open.
          return args if arguments.any?(Prism::SplatNode)

          method_types = method_definition.method_types
          return args if KeywordArguments.any_declares?(method_types)

          KeywordArguments.none_takes_count?(method_types, args.size) ? args[0...-1] : args
        end
      end
    end
  end
end
