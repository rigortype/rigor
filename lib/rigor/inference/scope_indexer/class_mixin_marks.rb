# frozen_string_literal: true

require "prism"

require_relative "hook_parameters"
require_relative "mixin_effects"
require_relative "../../scope/discovery_index"
require_relative "../../source/constant_path"

module Rigor
  module Inference
    module ScopeIndexer
      # Issue #3581 — the marks an `include` or `prepend` leaves when no table can say which class it mixes into, so
      # that `Scope::ResolutionChain::ClassMixed` can put the module on every chain:
      #
      # - on a receiver that is no constant and no lexical `self` ({ObjectExtensionMarks.receiver?}: a local, a
      #   parameter, a block parameter, a call), each constant argument, and `self`, takes
      #   {Scope::DiscoveryIndex::ENVELOPE_CLASS_MIXED_MARK};
      # - on a constant receiver (`K.prepend(Loud)`), each argument takes `[ENVELOPE_CLASS_MIXED_VIA_KIND, name]` for
      #   every name the receiver can denote, and the reader lists the module when one of them carries
      #   {Scope::DiscoveryIndex::ENVELOPE_CONSTANT_ALIAS_MARK}, which {.record_constant_alias} files for a constant
      #   write whose value may be another class (`K = Page`).
      #
      # Issue #3761 — an `extend` on such a receiver reaches the module ({.record_unknown}), a hook's mixin on its own
      # parameter marks the module the hook is written in ({.record_hook}, {HookParameters.host}), and a call of a hook
      # by name reaches the module it is called on ({.record_hook_call}); `ResolutionChain::ClassMixed` lists what a
      # reached module's hooks mix in.
      #
      # An argument that names no constant marks nothing: a local's `prepend(item)` is far more often `Array#prepend`
      # or `String#prepend` than a mixin. A receiver that is provably no project class marks nothing either
      # ({.fresh_local?}): a local whose every write in its local scope is `Module.new`, `Class.new` (with no
      # argument), `const_set(name, Module.new)` (or `Class.new`), an array or a hash literal. A local with no write
      # there, a parameter, a block parameter (a `Class.new` block's included: a constant write or `const_set` anywhere
      # can name the class), or any other write is read as possibly holding any class. So is a hook's parameter, except
      # where {HookParameters.host} reads it as the hook's own: then the mark is the hook's, and conditional.
      #
      # `ScopeIndexer.record_surface_evidence` calls {.record} outside method bodies, and
      # `ScopeIndexer.record_def_body_evidence` calls {.record_def_body} in them. They call back
      # `ScopeIndexer.mixin_call_view`, `constant_receiver_candidates` and `record_surface_mark`, and
      # {ObjectExtensionMarks.receiver?}.
      module ClassMixinMarks
        module_function

        # The nodes a local scope stops at: a local of the enclosing scope is not visible in their bodies.
        SCOPE_GATES = [Prism::DefNode, Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode].freeze
        # The writes that bind a local to a value the reader cannot follow.
        OPAQUE_WRITES = [
          Prism::LocalVariableTargetNode, Prism::LocalVariableOperatorWriteNode, Prism::LocalVariableOrWriteNode,
          Prism::LocalVariableAndWriteNode, Prism::RequiredParameterNode, Prism::OptionalParameterNode,
          Prism::RestParameterNode, Prism::RequiredKeywordParameterNode, Prism::OptionalKeywordParameterNode,
          Prism::KeywordRestParameterNode, Prism::BlockParameterNode, Prism::BlockLocalVariableNode
        ].freeze
        FACTORIES = %w[Module Class].freeze
        LOOKUPS = %i[const_get constantize safe_constantize].freeze
        private_constant :SCOPE_GATES, :OPAQUE_WRITES, :FACTORIES, :LOOKUPS

        # The marks of a mixin call outside a method body; `tables.root` is the walked file.
        def record(node, qualified_prefix, tables)
          record_hook_call(node, qualified_prefix, tables)
          kind, arguments, = ScopeIndexer.mixin_call_view(node)
          return unless arguments && MIXIN_KINDS.include?(kind)

          receiver = node.receiver
          if constant?(receiver)
            record_via(kind, receiver, arguments, qualified_prefix, tables)
          elsif ObjectExtensionMarks.receiver?(receiver)
            scope = enclosing_scope(tables.root, node)
            return if fresh_local?(receiver, scope)

            record_unknown(kind, receiver, arguments, qualified_prefix, tables, scope)
          end
        end

        # The marks of a mixin call in the body of `def_node`, a `def` on `side` (`:singleton` for `def self.x` or a
        # `class << self` body).
        def record_def_body(def_node, side, node, qualified_prefix, tables)
          record_hook_call(node, qualified_prefix, tables)
          kind, arguments, = ScopeIndexer.mixin_call_view(node)
          return unless arguments && MIXIN_KINDS.include?(kind)

          receiver = node.receiver
          return record_via(kind, receiver, arguments, qualified_prefix, tables) if constant?(receiver)
          return unless ObjectExtensionMarks.receiver?(receiver)
          return if fresh_local?(receiver, def_node)

          host = HookParameters.host(def_node, side, receiver, qualified_prefix)
          return record_hook(kind, arguments, host, qualified_prefix, tables) if host

          record_unknown(kind, receiver, arguments, qualified_prefix, tables, def_node)
        end

        # Issue #3761 — a mixin call on a receiver no table names: an `include` or `prepend` lists the module
        # ({.record_mixed}); an `extend` reaches it ({Scope::DiscoveryIndex::ENVELOPE_CLASS_REACHED_MARK}), so the
        # modules its hooks mix into their parameter are listed, and not the module itself, whose methods land on the
        # receiver's singleton.
        def record_unknown(kind, receiver, arguments, qualified_prefix, tables, scope)
          if kind == :extend
            return each_module_name(arguments, qualified_prefix) do |name|
              ScopeIndexer.record_surface_mark(tables, name, Scope::DiscoveryIndex::ENVELOPE_CLASS_REACHED_MARK)
            end
          end

          record_mixed(arguments, qualified_prefix, tables, constructed_classes(receiver, scope, qualified_prefix))
        end

        # Issue #3761 — a hook's mixin on its own parameter ({.hook_host}): `host`, the module the hook is written in,
        # takes a `<hook-mixes:M>` (`include`, `prepend`) or `<hook-extends:M>` (`extend`) mark per module `M`, which
        # `ResolutionChain::ClassMixed` reads only when `host` is reached.
        def record_hook(kind, arguments, host, qualified_prefix, tables)
          index = Scope::DiscoveryIndex
          each_module_name(arguments, qualified_prefix) do |name|
            mark = kind == :extend ? index.hook_extends_mark(name) : index.hook_mixes_mark(name)
            ScopeIndexer.record_surface_mark(tables, host, mark)
            ScopeIndexer.record_surface_mark(tables, host, index::ENVELOPE_HOOK_TARGETS_MARK)
          end
        end

        # Issue #3761 — a call of a mixin hook by name (`Hooked.included(Page)`, `Hooked.send(:extend_object, k)`) runs
        # it on a target no table names: a constant receiver's names, or the lexical module for an implicit or `self`
        # receiver, take {Scope::DiscoveryIndex::ENVELOPE_CLASS_REACHED_MARK}; any other receiver (or `self` at the top
        # level) {Scope::DiscoveryIndex::ENVELOPE_CLASS_REACHED_ANY_MARK}, which reaches every module.
        def record_hook_call(node, qualified_prefix, tables)
          return unless HookParameters.call?(node)

          index = Scope::DiscoveryIndex
          receiver = node.receiver
          names = if constant?(receiver)
                    ScopeIndexer.constant_receiver_candidates(receiver, qualified_prefix)
                  elsif (receiver.nil? || receiver.is_a?(Prism::SelfNode)) && !qualified_prefix.empty?
                    [qualified_prefix.join("::")]
                  end
          unless names
            return ScopeIndexer.record_surface_mark(tables, index::ENVELOPE_HOOK_REACH_BUCKET,
                                                    index::ENVELOPE_CLASS_REACHED_ANY_MARK)
          end

          names.each { |name| ScopeIndexer.record_surface_mark(tables, name, index::ENVELOPE_CLASS_REACHED_MARK) }
        end

        # A constant write whose value may be another class or module ({.alias_value?}) marks each name it can denote
        # with {Scope::DiscoveryIndex::ENVELOPE_CONSTANT_ALIAS_MARK}, which tells `ResolutionChain::ClassMixed` that a
        # mixin on that constant reaches a class no table names.
        def record_constant_alias(node, qualified_prefix, tables)
          return unless alias_value?(node.value)

          names = if node.respond_to?(:target)
                    ScopeIndexer.constant_receiver_candidates(node.target, qualified_prefix)
                  else
                    [[*qualified_prefix, node.name.to_s].join("::")]
                  end
          names.each do |name|
            ScopeIndexer.record_surface_mark(tables, name, Scope::DiscoveryIndex::ENVELOPE_CONSTANT_ALIAS_MARK)
          end
        end

        # A value that may be a class or module other than one it creates: a constant reference, a `const_get`-family
        # call, or a branch, `||`, `&&` or parenthesis holding one.
        def alias_value?(value)
          case value
          when Prism::ConstantReadNode, Prism::ConstantPathNode then true
          when Prism::CallNode then LOOKUPS.include?(value.name)
          when Prism::IfNode, Prism::UnlessNode, Prism::OrNode, Prism::AndNode, Prism::ParenthesesNode,
               Prism::StatementsNode, Prism::ElseNode
            value.compact_child_nodes.any? { |child| alias_value?(child) }
          else false
          end
        end

        # The class-mixed mark on each module, or, when the receiver is the singleton class of objects of `classes`
        # alone, a class mark naming each such class.
        def record_mixed(arguments, qualified_prefix, tables, classes)
          index = Scope::DiscoveryIndex
          each_module_name(arguments, qualified_prefix) do |name|
            next ScopeIndexer.record_surface_mark(tables, name, index::ENVELOPE_CLASS_MIXED_MARK) unless classes

            ScopeIndexer.record_surface_mark(tables, name, index::ENVELOPE_CLASS_MIXED_ON_MARK)
            classes.each { |klass| ScopeIndexer.record_surface_mark(tables, name, index.class_mixed_on_mark(klass)) }
          end
        end

        # The classes `receiver` reaches objects of when it is `x.singleton_class` and every write of the local `x` in
        # `scope` is `C.new(...)` on a constant `C`; nil otherwise. A `Class.new` or `Module.new` local is
        # {.fresh_local?} already.
        def constructed_classes(receiver, scope, qualified_prefix)
          return nil unless ScopeIndexer.singleton_class_of_receiver?(receiver) && scope

          object = receiver.receiver
          return nil unless object.is_a?(Prism::LocalVariableReadNode)

          writes = []
          each_write(scope, object.name, true) { |write| writes << write }
          return nil if writes.empty? || !writes.all? { |write| constructed?(write) }

          classes = writes.flat_map do |write|
            ScopeIndexer.constant_receiver_candidates(write.value.receiver, qualified_prefix)
          end
          classes.empty? ? nil : classes.uniq
        end

        def constructed?(write)
          value = write.is_a?(Prism::LocalVariableWriteNode) && write.value
          value.is_a?(Prism::CallNode) && value.name == :new && constant?(value.receiver)
        end

        # A mixin call on a constant receiver: an `include` or `prepend` files `[ENVELOPE_CLASS_MIXED_VIA_KIND, K]` per
        # name `K` the receiver may denote; an `extend` the class mark `:"<class-reached-via:K>"` (#3761).
        def record_via(kind, receiver, arguments, qualified_prefix, tables)
          index = Scope::DiscoveryIndex
          receivers = ScopeIndexer.constant_receiver_candidates(receiver, qualified_prefix)
          each_module_name(arguments, qualified_prefix) do |name|
            if kind == :extend
              receivers.each { |via| ScopeIndexer.record_surface_mark(tables, name, index.class_reached_via_mark(via)) }
              next ScopeIndexer.record_surface_mark(tables, name, index::ENVELOPE_CLASS_REACHED_VIA_MARK)
            end

            ScopeIndexer.record_surface_mark(tables, name, index::ENVELOPE_CLASS_MIXED_VIA_MARK)
            receivers.each do |via|
              key = [index::ENVELOPE_CLASS_MIXED_VIA_KIND, via]
              ScopeIndexer.record_envelope(tables.envelopes, name, key, Source::ParameterEnvelope::OPAQUE)
            end
          end
        end

        # Each name a constant argument (or `self`, the enclosing module) may denote.
        def each_module_name(arguments, qualified_prefix, &)
          arguments.each do |argument|
            names = ScopeIndexer.constant_receiver_candidates(argument, qualified_prefix)
            names = [qualified_prefix.join("::")] if argument.is_a?(Prism::SelfNode) && !qualified_prefix.empty?
            names.each(&)
          end
        end

        # Whether `receiver` is a local whose every write in `scope` (a `def`, a class or module body, or the program)
        # builds a module, a class or a collection literal, so that it holds no class the project declares.
        def fresh_local?(receiver, scope)
          return false unless receiver.is_a?(Prism::LocalVariableReadNode) && scope

          writes = []
          each_write(scope, receiver.name, true) { |write| writes << write }
          !writes.empty? && writes.all? { |write| write.is_a?(Prism::LocalVariableWriteNode) && fresh?(write.value) }
        end

        # Each write of the local `name` in `node`'s local scope: a plain write, or a binding the reader cannot follow
        # ({OPAQUE_WRITES}). {HookParameters} counts a hook parameter's writes with it.
        def each_write(node, name, top, &)
          return if !top && SCOPE_GATES.any? { |gate| node.is_a?(gate) }

          if (node.is_a?(Prism::LocalVariableWriteNode) || OPAQUE_WRITES.any? { |kind| node.is_a?(kind) }) &&
             node.name == name
            yield node
          end
          node.compact_child_nodes.each { |child| each_write(child, name, false, &) }
        end

        def fresh?(value)
          return true if value.is_a?(Prism::ArrayNode) || value.is_a?(Prism::HashNode)
          return false unless value.is_a?(Prism::CallNode)
          return factory?(value) if value.name == :new

          value.name == :const_set && factory?(value.arguments&.arguments&.[](1))
        end

        # An argument-less `Class.new` or `Module.new`: `Class.new(Page)` builds a subclass of a project class, whose
        # objects run `Page`'s methods (#3761).
        def factory?(node)
          node.is_a?(Prism::CallNode) && node.name == :new && node.arguments.nil? && constant?(node.receiver) &&
            FACTORIES.include?(Source::ConstantPath.qualified_name(node.receiver)&.delete_prefix("::"))
        end

        # The innermost `def`, class, module or singleton-class body, or the program, that holds `node`.
        def enclosing_scope(root, node)
          offset = node.location.start_offset
          scope = root
          current = root
          loop do
            child = current.compact_child_nodes.find do |each|
              location = each.location
              location.start_offset <= offset && offset < location.end_offset && !each.equal?(node)
            end
            return scope if child.nil?

            scope = child if SCOPE_GATES.any? { |gate| child.is_a?(gate) }
            current = child
          end
        end

        def constant?(node) = node.is_a?(Prism::ConstantReadNode) || node.is_a?(Prism::ConstantPathNode)
        private_class_method :record_mixed, :record_via, :record_unknown, :record_hook, :record_hook_call,
                             :each_module_name, :fresh_local?, :fresh?, :factory?,
                             :constructed_classes, :constructed?, :enclosing_scope, :constant?, :alias_value?
      end
    end
  end
end
