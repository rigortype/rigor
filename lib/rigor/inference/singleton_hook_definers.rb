# frozen_string_literal: true

module Rigor
  module Inference
    # The Ruby hooks that may define a singleton method on a class ahead of a `def self.x` the class only inherits,
    # read by `CallLadder::ProjectSingleton`'s withholding: when one may run, the inherited `def` is withheld and the
    # call types `Dynamic`. Neither reads which name the hook defines, as the `extended` arm does not.
    #
    # - An `inherited` hook anywhere on the chain past the receiver's own entry runs when the receiver's class is
    #   created (`def self.inherited(s) = s.define_singleton_method(:x)`): a class's `def self.inherited`, or an
    #   `inherited` an extended module defines.
    # - Issue #3373 — a module's `def self.included(base)` hook runs when a class nearer than the `def`'s owner
    #   includes it (`base.define_singleton_method(:x) { … }`), read off the chain
    #   ({Scope::ResolutionChain#included_hook_before?}) for a hook whose body may define one
    #   ({.may_define_singleton?}).
    module SingletonHookDefiners
      module_function

      def ahead?(chain, receiver, owner, scope)
        (receiver != owner && inherited_hook?(chain, receiver, scope)) || included_hook?(chain, owner, scope)
      end

      def inherited_hook?(chain, receiver, scope)
        chain.entries.any? do |entry|
          next false if entry.external? || entry.name == receiver

          if entry.side == :singleton
            !scope.singleton_def_for(entry.name, :inherited).nil?
          else
            scope.discovered_method?(entry.name, :inherited, :instance)
          end
        end
      end

      def included_hook?(chain, owner, scope)
        chain.included_hook_before?(owner, scope) { |hook| may_define_singleton?(hook) }
      end

      # The calls an `included` hook may make on its includer without defining a singleton method on it: they add a
      # module, which the chain reads as a hook-extended entry (#1592).
      MIXIN_CALLS = %i[extend include prepend].to_set.freeze
      private_constant :MIXIN_CALLS

      # Whether an `included` hook's body may define a singleton method on the includer. Only the hook that runs
      # `base.extend(ClassMethods)` and its kin is read as defining nothing: a body that is empty, or whose every
      # statement is `<includer>.extend`, `.include` or `.prepend` of constants, with the includer the hook's one
      # required parameter. Withholding for it would leave every inherited `def self.x` and every hook-extended
      # method untyped. Anything else may define one, however it reaches the includer (a DSL call on it, an alias,
      # a helper, `eval`), and so does a hook that is not a plain `def`.
      def may_define_singleton?(hook)
        return true unless hook.is_a?(Prism::DefNode)

        statements = hook_statements(hook.body)
        return false if statements.empty?

        includer = sole_required_parameter(hook.parameters)
        includer.nil? || !statements.all? { |statement| mixin_statement?(statement, includer) }
      end

      def hook_statements(body)
        case body
        when nil then []
        when Prism::StatementsNode then body.body
        else [body]
        end
      end

      def sole_required_parameter(parameters)
        return nil if parameters.nil? || parameters.requireds.size != 1
        return nil unless parameters.optionals.empty? && parameters.rest.nil? && parameters.posts.empty? &&
                          parameters.keywords.empty? && parameters.keyword_rest.nil? && parameters.block.nil?

        parameter = parameters.requireds.first
        parameter.is_a?(Prism::RequiredParameterNode) ? parameter.name : nil
      end

      def mixin_statement?(statement, includer)
        return false unless statement.is_a?(Prism::CallNode) && MIXIN_CALLS.include?(statement.name)
        return false if statement.block
        unless statement.receiver.is_a?(Prism::LocalVariableReadNode) && statement.receiver.name == includer
          return false
        end

        arguments = statement.arguments&.arguments || []
        !arguments.empty? && arguments.all? { |arg| arg.is_a?(Prism::ConstantReadNode) || arg.is_a?(Prism::ConstantPathNode) }
      end
    end
  end
end
