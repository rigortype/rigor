# frozen_string_literal: true

require "prism"
require_relative "../../analysis/parse_error_filter"

require_relative "../../source/reflective_call"

module Rigor
  module LanguageServer
    class DefinitionProvider
      # #143 S4 (issue #3564) — what {Corpus} reads of one Ruby file: the classes and modules it declares or reopens,
      # and every `include`, `prepend` and `extend` it writes. It reads the file's tree alone: no table and no scope.
      #
      # - A *declaration* is a `class` or `module` body, a `Class.new` / `Module.new` block, or a block a constant
      #   receives through `class_eval` and its siblings, with the name as the file spells it under its lexical
      #   nesting, the superclass as spelled, the mixins its body (`self` there) takes, and its source text.
      # - A *mixin* is an `include`, `prepend` or `extend` on `self` (implicit or written), on a constant, or through
      #   a reflective call ({Source::ReflectiveCall}: `send`, a `method(:include)` handle, `bind_call`) that names
      #   one with a literal: its argument as spelled (`:self`, or `:dynamic` for anything that is no constant), the
      #   lexical nesting it is read under, and the declaration it lands on (nil at the top level).
      # - A *wild* mixin is one whose target is no constant and no `self`: a local, a parameter, a call
      #   (`x.extend(M)`, `base.include(M)`, `x.singleton_class.include(M)`, `send(:extend, M)` on such a receiver), an
      #   `extend_object` of anything but `self` or a constant, and a mixin in `class << x` for such an `x`. Its
      #   target may be any object.
      # - A *hook* mixin is one on the parameter of a declaration's `self.included(base)`, `extended(base)`,
      #   `prepended(base)` or `inherited(sub)` hook (`base.extend(ClassMethods)`, `base.send(:include, M)`, an
      #   `include` in `base.class_eval { }`): its target is whatever includes, extends, prepends or subclasses the
      #   hook's owner, not any object.
      # - A wild call whose every argument is `Const.new(…)` is kept apart as the constants it names
      #   (`target_root.prepend(MenuItem.new(…))`, a tree's own `prepend`): it is a mixin only where one of them is a
      #   `Module` (a class that subclasses `Module` builds one), which {Corpus} decides.
      class CorpusFacts
        Decl = Data.define(:name, :superclass, :mixins, :text)
        Mixin = Data.define(:argument, :nesting, :target)
        Hook = Data.define(:argument, :nesting, :owner, :kind)
        Instance = Data.define(:constant, :nesting)
        # `parsed` is false for a file that does not parse, whose facts are empty: Ruby cannot load it as it stands (an
        # ERB template kept under a `.rb` name).
        Facts = Data.define(:decls, :mixins, :wild, :hooks, :instances, :parsed)

        MIXINS = %i[include prepend extend].to_set.freeze
        EVALS = %i[class_eval class_exec module_eval module_exec].to_set.freeze
        BUILDERS = %i[new].to_set.freeze
        HOOKS = %i[included extended prepended inherited].to_set.freeze
        CONSTANTS = [Prism::ConstantReadNode, Prism::ConstantPathNode].freeze
        # The arguments that are no module: `Module#include` raises on them, so a call that passes only these is
        # another method of the name (`rdoc_files.include("README")`).
        LITERALS = [Prism::StringNode, Prism::InterpolatedStringNode, Prism::XStringNode, Prism::SymbolNode,
                    Prism::InterpolatedSymbolNode, Prism::IntegerNode, Prism::FloatNode, Prism::RationalNode,
                    Prism::ImaginaryNode, Prism::ArrayNode, Prism::HashNode, Prism::KeywordHashNode, Prism::NilNode,
                    Prism::TrueNode, Prism::FalseNode, Prism::RegularExpressionNode,
                    Prism::InterpolatedRegularExpressionNode, Prism::RangeNode].freeze
        private_constant :MIXINS, :EVALS, :BUILDERS, :HOOKS, :CONSTANTS, :LITERALS

        # The facts of `bytes`, parsed for the Ruby `version` the project targets; a file that does not parse has none
        # (`parsed` false).
        def self.read(bytes, version = "latest")
          result = Prism.parse(bytes, version: version)
          return new.read(result.value) if Analysis::ParseErrorFilter.clean?(result, version)

          Facts.new(decls: [], mixins: [], wild: 0, hooks: [], instances: [], parsed: false)
        end

        def initialize
          @decls = []
          @mixins = []
          @hooks = []
          @wild = 0
          @instances = []
          @hook = nil
          @singleton = false
        end

        def read(root)
          visit(root, [], nil)
          Facts.new(decls: @decls.map { |decl| finish(decl) }.freeze, mixins: @mixins.freeze, wild: @wild,
                    hooks: @hooks.freeze, instances: @instances.freeze, parsed: true)
        end

        private

        # `decl` is the open declaration as a Hash (`self` there), or nil at the top level or where `self` is no
        # declaration the file names (a `def` body counts as its declaration's).
        def visit(node, nesting, decl)
          case node
          when nil then nil
          when Prism::ClassNode, Prism::ModuleNode then declaration(node, nesting)
          when Prism::SingletonClassNode then singleton_class(node, nesting, decl)
          when Prism::ConstantWriteNode, Prism::ConstantPathWriteNode then constant_write(node, nesting, decl)
          when Prism::CallNode then call(node, nesting, decl)
          when Prism::DefNode then define(node, nesting, decl)
          else node.compact_child_nodes.each { |child| visit(child, nesting, decl) }
          end
        end

        # A `def` body; a hook's body reads its parameter as the hook's targets ({#hook_of}).
        def define(node, nesting, decl)
          outer = @hook
          @hook = hook_of(node, decl)
          node.compact_child_nodes.each { |child| visit(child, nesting, decl) }
        ensure
          @hook = outer
        end

        # `def self.included(base)` (or `def included(base)` in `class << self`) of a named declaration.
        def hook_of(node, decl)
          return nil unless HOOKS.include?(node.name) && decl.is_a?(Hash) && decl[:name].is_a?(String)
          return nil unless node.receiver.is_a?(Prism::SelfNode) || (node.receiver.nil? && @singleton)

          parameter = node.parameters&.requireds&.first
          return nil unless parameter.is_a?(Prism::RequiredParameterNode)

          { parameter: parameter.name, owner: decl[:name], kind: node.name }
        end

        def hook_parameter?(node) = @hook && node.is_a?(Prism::LocalVariableReadNode) && node.name == @hook[:parameter]

        def declaration(node, nesting)
          name = qualify(nesting, spelled(node.constant_path))
          superclass = node.is_a?(Prism::ClassNode) ? spelled(node.superclass) : nil
          decl = declare(name, superclass, node.slice)
          visit(node.body, name.is_a?(String) ? [*nesting, name] : nesting, decl)
        end

        # `class << self` runs in its declaration; `class << Const` in that constant's; `class << x` in an object's.
        def singleton_class(node, nesting, decl)
          target = node.expression
          inner = if target.is_a?(Prism::SelfNode) then decl
                  elsif CONSTANTS.include?(target.class) then constant_decl(target, nesting, node.slice)
                  elsif hook_parameter?(target) then :hook
                  else :object
                  end
          singleton = @singleton
          @singleton = target.is_a?(Prism::SelfNode)
          visit(node.body, nesting, inner)
        ensure
          @singleton = singleton
        end

        # `Name = Class.new(Super) { … }` declares `Name`.
        def constant_write(node, nesting, decl)
          value = node.value
          return node.compact_child_nodes.each { |child| visit(child, nesting, decl) } unless builder?(value)

          name = qualify(nesting, node.is_a?(Prism::ConstantWriteNode) ? node.name.to_s : spelled(node.target))
          built(value, nesting, name)
        end

        def builder?(node)
          node.is_a?(Prism::CallNode) && BUILDERS.include?(node.name) && node.receiver.is_a?(Prism::ConstantReadNode) &&
            %i[Class Module].include?(node.receiver.name)
        end

        def built(call, nesting, name)
          superclass = call.receiver.name == :Class ? spelled(call.arguments&.arguments&.first) : nil
          decl = declare(name, superclass, call.slice)
          call.arguments&.arguments&.each { |argument| visit(argument, nesting, decl) }
          visit(call.block, nesting, decl)
        end

        def call(node, nesting, decl)
          return built(node, nesting, nil) if builder?(node)

          read_call(node, nesting, decl)
          node.compact_child_nodes.each do |child|
            visit(child, nesting, decl) unless evaluated?(node) && child.equal?(node.block)
          end
        end

        def read_call(node, nesting, decl)
          arguments = node.arguments&.arguments || []
          if MIXINS.include?(node.name) then mixin(node.receiver, arguments, nesting, decl)
          elsif node.name == :extend_object then extend_object(arguments)
          elsif evaluated?(node) then evaluated(node, nesting, decl)
          elsif (invocation = Source::ReflectiveCall.invocation(node)) then sent(invocation, nesting, decl)
          end
        end

        def evaluated?(node) = EVALS.include?(node.name) && node.block

        # `Const.class_eval { … }` runs its block in `Const`; on any other receiver, in an object no name spells.
        def evaluated(node, nesting, decl)
          receiver = node.receiver
          inner = if receiver.nil? || receiver.is_a?(Prism::SelfNode) then decl
                  elsif CONSTANTS.include?(receiver.class) then constant_decl(receiver, nesting, node.block.slice)
                  elsif hook_parameter?(receiver) then :hook
                  else :object
                  end
          visit(node.block, nesting, inner)
        end

        # A reflective call that names a mixin, or `extend_object`, with a literal. Where a splat hides the object
        # that becomes `self` or where the arguments start (`instance_method(:extend).bind_call(*a)`), its target may
        # be any object.
        def sent(invocation, nesting, decl)
          name = invocation.method_name
          return unless MIXINS.include?(name) || name == :extend_object

          receiver = invocation.self_node
          arguments = Source::ReflectiveCall.argument_nodes(invocation)
          return @wild += 1 if receiver.nil? || arguments.nil?
          return extend_object(arguments) if name == :extend_object

          mixin(receiver == :implicit ? nil : receiver, arguments, nesting, decl)
        end

        def mixin(receiver, arguments, nesting, decl)
          return if literals?(arguments)

          target = if receiver.nil? || receiver.is_a?(Prism::SelfNode) then decl
                   elsif CONSTANTS.include?(receiver.class) then constant_decl(receiver, nesting, "")
                   elsif hook_parameter?(receiver) then :hook
                   else :object
                   end
          return wild(arguments, nesting) if target == :object
          return hooked(arguments, nesting) if target == :hook

          arguments.each do |argument|
            entry = Mixin.new(argument: argument_of(argument), nesting: nesting.dup.freeze,
                              target: target && target[:name])
            @mixins << entry
            target[:mixins] << entry if target
          end
        end

        # A mixin into an object no constant names, or a call of that name on any object, kept apart where every
        # argument is `Const.new(…)`.
        def wild(arguments, nesting)
          built = arguments.map { |argument| instance_of(argument) }
          return @wild += 1 if built.empty? || built.include?(nil)

          built.each { |constant| @instances << Instance.new(constant: constant, nesting: nesting.dup.freeze) }
        end

        def instance_of(node)
          return nil unless node.is_a?(Prism::CallNode) && node.name == :new && CONSTANTS.include?(node.receiver.class)

          constant = spelled(node.receiver)
          constant.is_a?(String) ? constant : nil
        end

        def hooked(arguments, nesting)
          arguments.each do |argument|
            @hooks << Hook.new(argument: argument_of(argument), nesting: nesting.dup.freeze, owner: @hook[:owner],
                               kind: @hook[:kind])
          end
        end

        # `Module#extend_object` takes one object; a call with any other count is another method of the name.
        def extend_object(arguments)
          return if arguments.size != 1 || literals?(arguments)
          return if arguments.all? { |argument| argument.is_a?(Prism::SelfNode) || CONSTANTS.include?(argument.class) }

          @wild += 1
        end

        def literals?(arguments) = !arguments.empty? && arguments.all? { |argument| LITERALS.include?(argument.class) }

        def argument_of(node)
          return :self if node.is_a?(Prism::SelfNode)

          spelled(node)
        end

        def constant_decl(node, nesting, text) = declare(qualify(nesting, spelled(node)), nil, text)

        def declare(name, superclass, text)
          decl = { name: name, superclass: superclass, mixins: [], text: text }
          @decls << decl
          decl
        end

        def finish(decl)
          Decl.new(name: decl[:name], superclass: decl[:superclass], mixins: decl[:mixins].freeze,
                   text: decl[:text].freeze)
        end

        # A constant's spelling without a leading `::`, `:dynamic` for any other node, nil for none.
        def spelled(node)
          return nil if node.nil?
          return :dynamic unless CONSTANTS.include?(node.class)

          text = node.slice.delete_prefix("::")
          text.match?(/\A[A-Z]\w*(::[A-Z]\w*)*\z/) ? text : :dynamic
        end

        def qualify(nesting, name)
          return name unless name.is_a?(String) && nesting.last

          "#{nesting.last}::#{name}"
        end
      end
    end
  end
end
