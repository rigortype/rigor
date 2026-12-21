# frozen_string_literal: true

require "prism"

module Rigor
  module Analysis
    module Reachability
      module Scan
        # A call's `send` spellings (`K.send(:include, Mix)`, `K.public_send(:const_get, "X")`) read as the call
        # they make, for the {DynamicSites} and {AncestrySites} readings alike.
        module SendSpellings
          private

          SENDS = %i[send public_send __send__].freeze
          private_constant :SENDS

          # Names that turn a String into a constant. `constantize` / `safe_constantize` are ActiveSupport;
          # `const_get` is core and may carry an explicit receiver (`Object.const_get`, `self.class.const_get`).
          DYNAMIC_RESOLVERS = %i[constantize safe_constantize const_get].freeze
          private_constant :DYNAMIC_RESOLVERS

          # A dynamic-resolution call as Ruby runs it. `Exporters.send(:const_get, "Csv")` and its `public_send` /
          # `__send__` spellings with a literal method name are `Exporters.const_get("Csv")`, the arguments after
          # the name being the call's (#4072). `location` is the written call's.
          ResolverCall = Data.define(:name, :receiver, :args, :location)
          private_constant :ResolverCall

          def send_call?(node) = SENDS.include?(node.name)

          # The method a `send` spelling names when its first argument is a literal symbol or string, as a
          # String: `to_sym` raises on a literal that is not valid in its encoding (`send("\xFF")`).
          def send_verb(args)
            verb = args.first
            verb.unescaped if verb.is_a?(Prism::SymbolNode) || verb.is_a?(Prism::StringNode)
          end

          # The {ResolverCall} `node` makes, or nil. A `send` whose method name is computed (`send(m, "Csv")`) or
          # names no resolver is not one.
          def resolver_call(node)
            args = node.arguments&.arguments || []
            return ResolverCall.new(node.name, node.receiver, args, node.location) if resolver?(node.name)
            return nil unless send_call?(node)

            name = send_verb(args)
            resolver = DYNAMIC_RESOLVERS.find { |candidate| candidate.name == name }
            resolver && ResolverCall.new(resolver, node.receiver, args.drop(1), node.location)
          end

          def resolver?(name) = DYNAMIC_RESOLVERS.include?(name)
        end
      end
    end
  end
end
