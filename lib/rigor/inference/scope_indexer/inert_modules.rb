# frozen_string_literal: true

require "prism"

require_relative "../../scope/discovery_index"
require_relative "../../source/constant_path"
require_relative "../../source/reflective_call"

module Rigor
  module Inference
    module ScopeIndexer
      # Issue #3762 — the not-inert mark the same-definer discharge (`Scope::ResolutionChain::ClassMixed.same_definer?`)
      # reads to decide that a listed module's closure is inert: nothing in it can change, at run time, which names
      # the module defines, and nothing hands the module to code that could.
      #
      # - {.record_body} marks a module {Scope::DiscoveryIndex::ENVELOPE_NOT_INERT_MARK} unless its `module` body holds
      #   only a `def`, an `include` / `prepend` / `extend` whose every argument is a constant, an argument-less
      #   visibility toggle, an `attr_*` of literal names, and a nested constant, class or module definition, and no
      #   method body it defines holds a nested `def`, an `undef` or `alias`, a `class <<` body, or, on any receiver, a
      #   call from `ScopeIndexer`'s `BODY_CALL_EXCLUDED` (past the loaders), `SURFACE_NAMING_CALLS` or
      #   `SURFACE_EVAL_CALLS`, a string `eval`, or any reflective invocation ({Source::ReflectiveCall}: a `send`
      #   spelling or a called `method(:m)` handle). A nested constant's value is held to the method-body test; a
      #   receiverless call in it is a body call, which `ClassMixed.every_name?` reads. The test is closed: any other
      #   shape marks the module, so no visibility call with arguments, `undef` or `alias` at body level is read,
      #   whatever it names.
      # - {.record_built_module} marks a module `Module.new` builds.
      #
      # The value-use half of the test is {ValueUses}. `ScopeIndexer.record_declaration_facts` calls {.record_body}.
      module InertModules
        module_function

        LOADERS = %i[require require_relative autoload autoload_relative].freeze
        FORBIDDEN_NODES = [Prism::DefNode, Prism::UndefNode, Prism::AliasMethodNode, Prism::SingletonClassNode].freeze
        CONSTANT_WRITES = [Prism::ConstantWriteNode, Prism::ConstantPathWriteNode].freeze
        NESTED_DEFINITIONS = [Prism::ModuleNode, Prism::ClassNode].freeze
        CONSTANTS = [Prism::ConstantReadNode, Prism::ConstantPathNode].freeze
        TOGGLES = %i[private public protected module_function].freeze
        ATTRS = %i[attr_reader attr_writer attr_accessor].freeze
        LITERAL_NAMES = [Prism::SymbolNode, Prism::StringNode].freeze
        private_constant :TOGGLES, :ATTRS, :LITERAL_NAMES, :LOADERS, :FORBIDDEN_NODES, :CONSTANT_WRITES,
                         :NESTED_DEFINITIONS, :CONSTANTS

        # Marks the module `node` (a `Prism::ModuleNode` named `child_prefix`) not inert unless its body passes.
        def record_body(node, child_prefix, tables)
          return if inert_body?(node.body)

          ScopeIndexer.record_surface_mark(tables, child_prefix.join("::"), Scope::DiscoveryIndex::ENVELOPE_NOT_INERT_MARK)
        end

        # Marks a module a constant write builds with `Module.new` not inert: its body is a block no test reads.
        def record_built_module(class_name, tables)
          ScopeIndexer.record_surface_mark(tables, class_name, Scope::DiscoveryIndex::ENVELOPE_NOT_INERT_MARK)
        end

        def inert_body?(body)
          return true if body.nil?
          return false unless body.is_a?(Prism::StatementsNode)

          singleton = false
          body.body.all? do |statement|
            singleton ||= statement.is_a?(Prism::CallNode) && statement.name == :module_function
            inert_statement?(statement, singleton)
          end
        end

        # A `self` the module's own code holds is the module, handed to whatever receives it: in a constant's value,
        # and in a singleton method's parameters or body (a `def` with a receiver, or any `def` after an argument-less
        # `module_function`, whose copy runs on the module).
        def inert_statement?(statement, singleton)
          case statement
          when Prism::DefNode then inert_def?(statement, singleton || !statement.receiver.nil?)
          when Prism::CallNode then admitted_call?(statement)
          when *CONSTANT_WRITES then quiet?(statement.value) && selfless?(statement.value, calls: false)
          when *NESTED_DEFINITIONS then true
          else false
          end
        end

        def inert_def?(node, singleton)
          quiet?(node.parameters) && quiet?(node.body) &&
            (!singleton || (selfless?(node.parameters, calls: true) && selfless?(node.body, calls: true)))
        end

        # Whether `node` holds no `self`. With `calls`, a receiverless call counts as one: in a singleton method it runs
        # on the module (`attr(:greet)`, `itself`, `tap { … }`, `method(:private)`).
        def selfless?(node, calls:)
          return true if node.nil?
          return false if node.is_a?(Prism::SelfNode) || (calls && node.is_a?(Prism::CallNode) && node.receiver.nil?)

          node.rigor_each_child { |child| return false unless selfless?(child, calls:) }
          true
        end

        def constant_mixin?(call)
          arguments = call.arguments&.arguments
          MIXIN_KINDS.include?(call.name) && call.receiver.nil? && call.block.nil? && !arguments.nil? &&
            !arguments.empty? && arguments.all? { |argument| CONSTANTS.any? { |kind| argument.is_a?(kind) } }
        end

        def admitted_call?(call) = constant_mixin?(call) || visibility_toggle?(call) || literal_attr?(call)

        # An argument-less `private` / `public` / `protected` / `module_function`: it changes only the visibility of
        # the literal `def`s after it, which the indexer attributes, and adds or removes no name.
        def visibility_toggle?(call)
          TOGGLES.include?(call.name) && call.receiver.nil? && call.arguments.nil? && call.block.nil?
        end

        # An `attr_*` whose every argument is a literal Symbol or String: the indexer records the names it generates
        # (`foo`, `foo=`) on the module as it records a `def`.
        def literal_attr?(call)
          arguments = call.arguments&.arguments
          ATTRS.include?(call.name) && call.receiver.nil? && call.block.nil? && !arguments.nil? &&
            !arguments.empty? && arguments.all? { |argument| LITERAL_NAMES.any? { |kind| argument.is_a?(kind) } }
        end

        # Whether a subtree holds no node and no call that may change what names a module defines.
        def quiet?(node)
          return true if node.nil?
          return false if loud?(node)

          node.rigor_each_child { |child| return false unless quiet?(child) }
          true
        end

        def loud?(node)
          return true if FORBIDDEN_NODES.any? { |kind| node.is_a?(kind) }
          return false unless node.is_a?(Prism::CallNode)

          name = node.name
          (BODY_CALL_EXCLUDED.include?(name) && !LOADERS.include?(name)) || SURFACE_NAMING_CALLS.include?(name) ||
            SURFACE_EVAL_CALLS.include?(name) || name == :eval || !Source::ReflectiveCall.invocation(node).nil?
        end

        private_class_method :inert_body?, :inert_statement?, :admitted_call?, :constant_mixin?, :visibility_toggle?,
                             :literal_attr?, :quiet?, :loud?, :inert_def?, :selfless?
      end
    end
  end
end
