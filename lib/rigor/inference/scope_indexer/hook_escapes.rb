# frozen_string_literal: true

require "prism"

require_relative "../../scope/discovery_index"
require_relative "../../source/constant_path"
require_relative "../../source/node_children"
require_relative "../../source/reflective_call"

module Rigor
  module Inference
    module ScopeIndexer
      # Issue #3761 — whether a module's constant is inert: one walk of a file that files, in the
      # {Scope::DiscoveryIndex::ENVELOPE_HOOK_REACH_BUCKET} bucket, `:"<escaped:M>"` for the last segment `M` of each
      # constant occurrence's name unless the occurrence is one of
      #
      # - the constant path of a `class` or `module` header (its definition or a reopening), or the target of a constant
      #   write;
      # - the parent of a `::` path (`M::X` is an occurrence of `M::X`, not of `M`);
      # - a constant argument of a literal `include`, `prepend` or `extend` whose receiver is none, `self` or a
      #   constant, written directly in a class, module or program body (not in a `def`, a block or a `class << x`
      #   body), whose effect the mixin tables record. Such an inert mixin files `:"<inert:M@R>"` instead, `R` being
      #   the last segment of the receiver or of the enclosing class: `ResolutionChain::ClassMixedHooks` reads `M` as
      #   reached when `R` is a constant some write binds (`K = pick; K.extend(T)`, `SC = Page; class SC; include T;
      #   end`), or when `R` is itself reached or listed (`module Z; extend T; end` with `k.prepend(Z)`).
      #
      # Anything else escapes: an assignment (`U = T`, `m = T`), an array element or splat, a receiver
      # (`T.method(:extend_object)`, `T.singleton_class`, `T.send(...)`), a superclass, `class << T`, and a mixin
      # argument in a `def` or a block (`included do extend T end`). So do shapes that name no constant, which escape
      # the lexical module: `self` as the argument of any mixin, `self` as a value outside a `def` (`REG << self`), a
      # mixin hook `def` written in a block or another `def` (it may land on some other module), and, outside a `def`,
      # `method(...)` or a `send` with a computed name on the implicit receiver. A mixin argument that is no constant,
      # no `self` and no literal (`extend(m)`, `include(*mods)`, `extend(Object.const_get(name))`) may be any module,
      # so it files {Scope::DiscoveryIndex::ENVELOPE_CLASS_REACHED_ANY_MARK}.
      #
      # A constant write whose value is no literal (plain, `||=`, a multiple assignment, a path write) files
      # `:"<written:K>"`, as does `const_set` with a literal name (through `send` too); one with a computed name files
      # {Scope::DiscoveryIndex::ENVELOPE_WRITTEN_ANY_MARK}. A `class` or `module` files `:"<declared:K>"`, in a block, a
      # `class << x` body or under a path no table names too, as does an `autoload` or `remove_const` with a literal
      # name; one with a computed name, or the name of a {BINDERS} method written as a Symbol or a String
      # (`method(:const_set)`), files {Scope::DiscoveryIndex::ENVELOPE_DECLARED_ANY_MARK} (#2851).
      #
      # `ResolutionChain::ClassMixedHooks` reads an escaped hook module as reached: a hook it does not see called may
      # run anywhere a value of the module went, so its mixins on its parameter are listed as before #3761. The walk
      # does not ask what a call does with the value; an unrecognised spelling costs precision, not correctness.
      module HookEscapes # rubocop:disable Metrics/ModuleLength
        module_function

        # The argument kinds that can never be a module.
        LITERALS = [
          Prism::StringNode, Prism::InterpolatedStringNode, Prism::XStringNode, Prism::SymbolNode,
          Prism::InterpolatedSymbolNode, Prism::IntegerNode, Prism::FloatNode, Prism::RationalNode,
          Prism::ImaginaryNode, Prism::NilNode, Prism::TrueNode, Prism::FalseNode, Prism::HashNode,
          Prism::KeywordHashNode, Prism::RegularExpressionNode, Prism::InterpolatedRegularExpressionNode,
          Prism::ArrayNode, Prism::RangeNode
        ].freeze
        # The contexts a hook `def` lands on the lexical module in.
        HOOK_DEF_CONTEXTS = %i[body singleton].freeze
        DEF_CONTEXTS = %i[def sdef].freeze
        # The methods that bind or unbind a constant.
        BINDERS = %w[const_set remove_const autoload].freeze
        private_constant :LITERALS, :HOOK_DEF_CONTEXTS, :DEF_CONTEXTS, :BINDERS

        # `in_module` is whether the innermost declaration is a `module`; `foreign` whether the walk is in a
        # `class << x` body whose `x` is not `self`; `singleton_defs` whether a `def` in the current body defines a
        # singleton method (`module_function` appears in it).
        State = Struct.new(:names, :any, :inert, :written, :written_any, :declared, :in_module, :foreign,
                           :singleton_defs)
        private_constant :State

        # Files the marks of the file `root` in `tables`.
        def record(root, tables)
          state = State.new({}, false, {}, {}, false, {}, false, false, false)
          walk(root, [], :body, state)
          index = Scope::DiscoveryIndex
          bucket = index::ENVELOPE_HOOK_REACH_BUCKET
          state.names.each_key { |name| ScopeIndexer.record_surface_mark(tables, bucket, index.escaped_mark(name)) }
          state.inert.each_key do |(name, receiver, spreads)|
            mark = spreads ? index.inert_mark(name, receiver) : index.inert_class_mark(name, receiver)
            ScopeIndexer.record_surface_mark(tables, bucket, mark)
          end
          state.written.each_key { |name| ScopeIndexer.record_surface_mark(tables, bucket, index.written_mark(name)) }
          state.declared.each_key { |name| ScopeIndexer.record_surface_mark(tables, bucket, index.declared_mark(name)) }
          ScopeIndexer.record_surface_mark(tables, bucket, index::ENVELOPE_WRITTEN_ANY_MARK) if state.written_any
          ScopeIndexer.record_surface_mark(tables, bucket, index::ENVELOPE_CLASS_REACHED_ANY_MARK) if state.any
        end

        # `context` is `:body` directly in a class, module or program body, `:singleton` in a `class << x` body written
        # there, `:block` in a block, lambda or expression outside a `def`, `:sdef` in a singleton `def` (`def self.x`,
        # a `def` in a `class << self` body, or any `def` of a body that calls `module_function`), and `:def` in any
        # other `def`, where `self` is not the module.
        def walk(node, prefix, context, state)
          case node
          when Prism::ClassNode, Prism::ModuleNode then walk_declaration(node, prefix, context, state)
          when Prism::SingletonClassNode then walk_singleton_class(node, prefix, context, state)
          when Prism::DefNode then walk_def(node, prefix, context, state)
          when Prism::BlockNode, Prism::LambdaNode then each_child(node, prefix, nest(context), state)
          when Prism::ConstantReadNode, Prism::ConstantPathNode then escape(node, prefix, state)
          # The write classes are spelled out: a `when *ARRAY` splat allocates an array on every node.
          when Prism::ConstantWriteNode, Prism::ConstantOrWriteNode, Prism::ConstantAndWriteNode,
               Prism::ConstantOperatorWriteNode
            walk_write(node.name, node.value, prefix, context, state)
          when Prism::ConstantPathWriteNode, Prism::ConstantPathOrWriteNode, Prism::ConstantPathAndWriteNode,
               Prism::ConstantPathOperatorWriteNode
            walk_write(node.target.name, node.value, prefix, context, state)
          when Prism::ConstantTargetNode, Prism::ConstantPathTargetNode then state.written[node.name] = true
          when Prism::SelfNode, Prism::AliasMethodNode, Prism::SymbolNode, Prism::StringNode
            walk_self_or_name(node, prefix, context, state)
          when Prism::CallNode then walk_call(node, prefix, context, state)
          else each_child(node, prefix, context, state)
          end
        end

        def nest(context) = DEF_CONTEXTS.include?(context) ? context : :block

        def each_child(node, prefix, context, state)
          return unless node.is_a?(Prism::Node)

          node.rigor_each_child { |child| walk(child, prefix, context, state) }
        end

        def walk_declaration(node, prefix, context, state)
          walk(node.superclass, prefix, nest(context), state) if node.is_a?(Prism::ClassNode) && node.superclass
          inner = Source::ConstantPath.declaration_prefix(prefix, node.constant_path)
          return state.any = true if inner.nil?

          state.declared[node.constant_path.name] = true
          saved = [state.in_module, state.foreign, state.singleton_defs]
          state.in_module = node.is_a?(Prism::ModuleNode)
          state.foreign = false
          state.singleton_defs = state.in_module && module_function_body?(node.body)
          each_child(node.body, inner, :body, state)
          state.in_module, state.foreign, state.singleton_defs = saved
        end

        def module_function_body?(body)
          body.is_a?(Prism::StatementsNode) &&
            body.body.any? { |statement| statement.is_a?(Prism::CallNode) && statement.name == :module_function }
        end

        def walk_singleton_class(node, prefix, context, state)
          own = node.expression.is_a?(Prism::SelfNode)
          walk(node.expression, prefix, nest(context), state) unless own
          saved = state.foreign
          state.foreign = !own
          each_child(node.body, prefix, context == :body ? :singleton : nest(context), state)
          state.foreign = saved
        end

        # `self` outside an instance `def` escapes the lexical module. So does an `alias` of a mixin hook, which may run
        # the hook under another name, unless it is in a `class << x` body whose `x` the walk of `x` already reads.
        # A {BINDERS} name written as a Symbol, a String or an `alias`'s may reach any constant's name.
        def walk_self_or_name(node, prefix, context, state)
          return (escape_lexical(prefix, state) if context != :def) if node.is_a?(Prism::SelfNode)

          unless node.is_a?(Prism::AliasMethodNode)
            state.declared[:*] = true if BINDERS.include?(node.unescaped)
            return
          end

          each_child(node, prefix, context, state)
          old = node.old_name
          hook = old.is_a?(Prism::SymbolNode) && Scope::DiscoveryIndex::MIXIN_HOOK_NAMES.any? do |name|
            name.name == old.unescaped
          end
          escape_lexical(prefix, state) if hook && !state.foreign
        end

        # A mixin hook `def` outside a body or `class << x` body may define the hook on another module.
        def walk_def(node, prefix, context, state)
          if Scope::DiscoveryIndex::MIXIN_HOOK_NAMES.include?(node.name) && !HOOK_DEF_CONTEXTS.include?(context)
            escape_lexical(prefix, state)
          end
          walk(node.receiver, prefix, nest(context), state) if node.receiver && !node.receiver.is_a?(Prism::SelfNode)
          inner = def_context(node, context, state)
          each_child(node.parameters, prefix, inner, state)
          each_child(node.body, prefix, inner, state)
        end

        # `:sdef` for a `def` whose `self` is the lexical module, else `:def`.
        def def_context(node, context, state)
          return :def unless state.in_module

          receiver = node.receiver
          singleton = receiver.is_a?(Prism::SelfNode) || (receiver.nil? && context == :singleton && !state.foreign) ||
                      (receiver.nil? && state.singleton_defs && context == :body)
          singleton ? :sdef : :def
        end

        def walk_write(name, value, prefix, context, state)
          state.written[name] = true unless literal_value?(value)
          walk(value, prefix, context, state)
        end

        def walk_call(node, prefix, context, state)
          record_constant_call(node, state)
          kind, arguments, via_send = ScopeIndexer.mixin_call_view(node)
          receiver = node.receiver
          return walk_plain_call(node, prefix, context, state) unless kind && !arguments.empty?

          inert = !via_send && context == :body &&
                  (receiver.nil? || receiver.is_a?(Prism::SelfNode) || constant?(receiver))
          walk(receiver, prefix, nest(context), state) if receiver && !receiver.is_a?(Prism::SelfNode)
          target = mixin_target(receiver, prefix, state) if inert
          arguments.each { |argument| walk_mixin_argument(argument, prefix, target, context, state) }
          walk(node.block, prefix, context, state) if node.block
        end

        # A call that mixes nothing in. In a module's own code (not an instance `def`), a call on the implicit
        # receiver runs on the module and may hand it out (`itself`, `tap { |m| … }`, `method(:extend_object)`, a
        # computed `send`, an `alias_method` of a hook), so it escapes the module unless it is on #3769's closed list
        # ({.takes_names?}). `Module.nesting` hands out every enclosing module. The block of an
        # evaluator with another receiver (`base.class_eval { … }`) runs with that receiver as `self`.
        def walk_plain_call(node, prefix, context, state)
          receiver = node.receiver
          implicit = receiver.nil? || receiver.is_a?(Prism::SelfNode)
          escape_lexical(prefix, state) if implicit && state.in_module && context != :def && !takes_names?(node)
          escape_nesting(prefix, state) if node.name == :nesting && state.in_module
          walk(receiver, prefix, context, state) unless implicit
          each_child(node.arguments, prefix, context, state)
          return unless node.block

          rebound = !implicit && HOOK_EVAL_CALLS.include?(node.name)
          walk(node.block, prefix, rebound ? :def : context, state)
        end

        # A visibility toggle or `module_function`, an `attr_*` or a `private_constant`, with no block and no argument
        # but a literal name: it hands nothing the module out.
        def takes_names?(node)
          name = node.name
          return false unless node.block.nil?
          return false unless VISIBILITY_TOGGLES.include?(name) || ATTR_MACROS.include?(name) ||
                              name == :private_constant

          node.arguments.nil? || node.arguments.arguments.all? do |argument|
            argument.is_a?(Prism::SymbolNode) || argument.is_a?(Prism::StringNode)
          end
        end

        # `const_set(:K, v)`, directly or through the `send` family or a handle ({Source::ReflectiveCall}), writes `K`,
        # and `const_get(:T)` (`const_get("A::T")`) hands out `T`. A computed name writes or hands out any constant.
        # `autoload(:K, path)` declares `K`, and so does `remove_const(:K)`, after which a mixin's `K` is read; a
        # computed name declares `*`.
        def record_constant_call(node, state)
          invocation = Source::ReflectiveCall.invocation(node)
          name = invocation ? invocation.method_name : node.name
          named = case name
                  when :const_set then state.written
                  when :const_get then state.names
                  when :autoload, :remove_const then state.declared
                  end
          return if named.nil?

          arguments = invocation ? Source::ReflectiveCall.argument_nodes(invocation) : node.arguments&.arguments
          last = literal_last_segment(arguments&.first)
          return named[last.to_sym] = true if last

          case name
          when :const_set then state.written_any = true
          when :const_get then state.any = true
          else state.declared[:*] = true
          end
        end

        # `[last segment, spreads]` for what an inert mixin lands on: its constant receiver, or the enclosing class or
        # module. `spreads` is false only for the enclosing class (or `Object` at the top level): a class cannot be
        # mixed in, so an escape of its value carries no hook's effect elsewhere. A constant receiver may be a module.
        def mixin_target(receiver, prefix, state)
          return [receiver.name, true] if constant?(receiver)
          return [:Object, false] if prefix.empty?

          [prefix.last.split("::").last.to_sym, state.in_module]
        end

        def walk_mixin_argument(argument, prefix, target, context, state)
          if constant?(argument)
            if target && Source::ConstantPath.qualified_name(argument)
              state.inert[[argument.name, *target]] = true
            else
              escape(argument, prefix, state)
            end
          elsif argument.is_a?(Prism::SelfNode)
            escape_lexical(prefix, state)
          else
            state.any = true unless LITERALS.any? { |kind| argument.is_a?(kind) }
            walk(argument, prefix, nest(context), state)
          end
        end

        # A value that can be no class: a literal, or `.freeze` of one.
        def literal_value?(value)
          return true if LITERALS.any? { |kind| value.is_a?(kind) }

          value.is_a?(Prism::CallNode) && value.name == :freeze && value.receiver &&
            LITERALS.any? { |kind| value.receiver.is_a?(kind) }
        end

        # The last segment of `node`'s name escapes: a module of that name anywhere is read as escaped, which over-reads
        # a same-named module elsewhere and costs precision only. A path under something other than a constant
        # (`expr::M`) walks its root.
        def escape(node, prefix, state)
          state.names[node.name] = true
          return unless node.is_a?(Prism::ConstantPathNode)

          root = node
          root = root.parent while root.is_a?(Prism::ConstantPathNode) && root.parent
          walk(root, prefix, :block, state) unless constant?(root)
        end

        def escape_lexical(prefix, state)
          return state.any = true if prefix.empty?

          state.names[prefix.last.split("::").last.to_sym] = true
        end

        # The last segment a literal constant name spells (`"A::T"` -> `"T"`), or nil. A literal whose bytes are not
        # valid in its encoding answers nil, so the caller reads it as a computed name (issue #4211).
        def literal_last_segment(node)
          return nil unless node.is_a?(Prism::SymbolNode) || node.is_a?(Prism::StringNode)

          text = node.unescaped
          return nil unless text.valid_encoding?

          last = text.split("::").last
          last unless last.nil? || last.empty?
        end

        def escape_nesting(prefix, state)
          prefix.each { |name| state.names[name.split("::").last.to_sym] = true }
        end

        def constant?(node) = node.is_a?(Prism::ConstantReadNode) || node.is_a?(Prism::ConstantPathNode)

        private_class_method :walk, :nest, :each_child, :walk_declaration, :module_function_body?,
                             :walk_singleton_class, :walk_self_or_name, :walk_def, :def_context, :walk_write,
                             :walk_call, :walk_plain_call, :takes_names?, :record_constant_call, :mixin_target,
                             :walk_mixin_argument, :literal_value?, :literal_last_segment, :escape, :escape_lexical,
                             :escape_nesting, :constant?
      end
    end
  end
end
