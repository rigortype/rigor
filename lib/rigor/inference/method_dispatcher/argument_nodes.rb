# frozen_string_literal: true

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

        # Issue #3651 — how many arguments a keyword hash built only of `**` splats (`f(a, **opts)`) passes to a
        # method that declares no keywords, which Ruby gives nothing when the hash is empty and one positional `Hash`
        # when it is not. `:none` for literal empty splats (`**{}`), `:either` where the hash may be empty, and nil
        # for any other call, a hash shape with a required key included. An empty shape answers `:either`: it may be
        # a stale read of a hash a callee filled (#3191). Meaningful only where {.keyword_hash_last?} holds.
        def double_splat_count(call_node, args)
          hash = call_node.arguments.arguments.last
          return :none if literal_empty_double_splat?(hash)
          return nil unless hash.elements.all?(Prism::AssocSplatNode)

          shape = args.last
          shape.is_a?(Type::HashShape) && !shape.required_keys.empty? ? nil : :either
        end

        # Issue #3099 — whether `argument` is a keyword hash built only of literal empty double splats (`**{}`),
        # which Ruby passes as no argument at all.
        def literal_empty_double_splat?(argument)
          argument.is_a?(Prism::KeywordHashNode) &&
            argument.elements.all? do |element|
              element.is_a?(Prism::AssocSplatNode) && element.value.is_a?(Prism::HashNode) &&
                element.value.elements.empty?
            end
        end

        # Classes no instance of which is a `Hash`. A `Nominal` of any other class may be a `Hash` subclass.
        NON_HASH_CLASSES = %w[
          Integer Float Rational Complex String Symbol Array Range Regexp NilClass TrueClass FalseClass Proc
        ].to_set.freeze
        private_constant :NON_HASH_CLASSES

        # Issues #3157 / #1813 — whether no value of `type` is a `Hash`, so a splatted array whose last element it
        # types cannot pass that element as keywords (a `ruby2_keywords` hash). Anything this does not recognise
        # answers false. A `Constant` never carries a `Hash` (it holds scalars only).
        def provably_not_hash?(type)
          case type
          when Type::Constant, Type::Tuple, Type::IntegerRange then true
          when Type::Nominal then NON_HASH_CLASSES.include?(type.class_name)
          when Type::Union then type.members.all? { |member| provably_not_hash?(member) }
          when Type::Refined, Type::Difference then provably_not_hash?(type.base)
          else false
          end
        end
      end
    end
  end
end
