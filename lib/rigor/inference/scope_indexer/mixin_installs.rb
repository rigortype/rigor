# frozen_string_literal: true

require "prism"

require_relative "../../scope/discovery_index"
require_relative "../../source/node_walker"
require_relative "../../source/reflective_call"
require_relative "mixin_installs/scan"
require_relative "mixin_installs/computed"

module Rigor
  module Inference
    module ScopeIndexer
      # Issue #3581 (#3732 fix rounds 2 and 3) — the names a module puts on a class no table names when the class mixes
      # it in, beyond its own methods, which `Scope::ResolutionChain::ClassMixed` reads for a listed module and each
      # entry of its closure. The walk is an allowlist: a hook, an eval or a rewriting body call is read only when each
      # part of it is a form below, and anything else files `"*"` (every name) at that spot, so nothing it skipped
      # survives as a name it answers. Each is a `discovered_parameter_envelopes` entry on the module:
      #
      # - `[ENVELOPE_HOOK_INSTALLS_KIND, name]` — a mixin hook ({Scope::DiscoveryIndex::MIXIN_HOOK_NAMES} in its
      #   singleton context) defines `name` on its parameter: a literal `define_method`, `attr_*` or `alias_method`
      #   (or its `send` spelling) on it, a `def`, `alias` or such a definer in a `class_eval`-family block on it, or a
      #   `def param.name` (`append_features` and `prepend_features` are read the same way: without `super` they mix
      #   nothing in, so reading them adds names at most). The hook may also only query its parameter or change
      #   visibility ({Scan::NEUTRAL}), and call what never touches it. Any other use of the parameter (a read outside a
      #   call on it, an unknown call on it, a string or block-argument eval, `self` escaping an eval block, a
      #   `class <<` on it, a rewrite of the module's own `self`) files `"*"`, and so does a hook with a parameter list
      #   other than plain positional names or on a constant receiver (`def Loud.included`).
      # - `[ENVELOPE_HOOK_MIXIN_KIND, name]` — such a hook (or a string eval of the body) includes, prepends or extends
      #   with the constant `name` (each name the constant may denote), whose own names the reader adds.
      # - `[ENVELOPE_HOOK_READ_KIND, hook]` — the walk read the singleton method `hook`. The reader takes a hook the
      #   module defines with no such entry as defining every name.
      # - `[ENVELOPE_LITERAL_DEFINES_KIND, name]` — a class or module body defines `name` under a computed spelling the
      #   walk reads: a `define_method`, `attr_*` or `alias_method` whose name is the block parameter of an iterator
      #   over a literal Symbol or String array the block never reassigns, or a string `class_eval` whose source, with
      #   that parameter put in each hole, parses to statements the walk reads. `"*"` stands for one it does not read,
      #   and for every `<dynamic>` or open-names mark a body call leaves that it did not read completely
      #   ({.unexplained_surface}).
      #
      # `ScopeIndexer.record_def_body_evidence` calls {.record_hook} once per `def`, {ClassMixinMarks.record} calls
      # {.record_computed} for each call outside a method body, and `ScopeIndexer.record_surface_mark` calls
      # {.unexplained_surface}.
      module MixinInstalls
        module_function

        WILDCARD = "*"

        # What a walk read: the names, the constants mixed in, and whether some part was unread (every name).
        Reading = Struct.new(:names, :mixins, :every)
        # A walk's view of a spot ({Scan}): the hook's parameter names, whether `self` is the class mixing the module
        # in (an eval block on the parameter, a string eval's source), and the lexical prefix constants resolve
        # against.
        Context = Data.define(:params, :self_base, :prefix)

        # The entries a `def_node` that is a mixin hook ({Scope::DiscoveryIndex::MIXIN_HOOK_NAMES}) files on the
        # module `qualified_prefix` names, in its singleton context (`side` `:singleton`).
        def record_hook(def_node, side, qualified_prefix, tables)
          return unless Scope::DiscoveryIndex::MIXIN_HOOK_NAMES.include?(def_node.name)

          receiver = def_node.receiver
          if constant?(receiver)
            owners = ScopeIndexer.constant_receiver_candidates(receiver, qualified_prefix)
            return owners.each { |owner| install(tables, owner, WILDCARD) }
          end
          return if side != :singleton || qualified_prefix.empty?

          owner = qualified_prefix.join("::")
          file(tables, owner, read_hook(def_node, qualified_prefix), Scope::DiscoveryIndex::ENVELOPE_HOOK_INSTALLS_KIND)
          entry(tables, owner, Scope::DiscoveryIndex::ENVELOPE_HOOK_READ_KIND, def_node.name.to_s)
        end

        # The entries a call outside a method body files on the class `self` is there (`qualified_prefix`): the names
        # of a computed definer or a string eval ({Computed}).
        def record_computed(node, qualified_prefix, tables, root)
          name, arguments, target = spelled(node)
          singleton_hook(node, name, arguments, target, qualified_prefix, tables)
          return if qualified_prefix.empty? || !self_target?(target)

          reading = Computed.reading(node, name, arguments, qualified_prefix, root)
          return unless reading

          file(tables, qualified_prefix.join("::"), reading,
               Scope::DiscoveryIndex::ENVELOPE_LITERAL_DEFINES_KIND)
        end

        # A `<dynamic>` or open-names mark recorded on `owner`: every name, unless the spot the walk is at
        # (`tables.surface_call`) is one this walk reads completely on `owner` itself: a body call {.record_computed}
        # reads (`[:call, node, qualified_prefix]`), or a mixin hook {.record_hook} reads (`[:def, def_node,
        # qualified_prefix, side]`).
        def unexplained_surface(tables, owner)
          call = tables.respond_to?(:surface_call) ? tables.surface_call : nil
          return if call && complete?(call, owner, tables)

          literal_defines(tables, owner, [WILDCARD])
        end

        def complete?(call, owner, tables)
          kind, node, qualified_prefix, side = call
          return false if qualified_prefix.empty? || owner != qualified_prefix.join("::")
          return hook_complete?(node, side, qualified_prefix) if kind == :def

          name, arguments, target = spelled(node)
          return false unless self_target?(target)

          reading = Computed.reading(node, name, arguments, qualified_prefix, tables.root)
          !reading.nil? && !reading.every
        end

        def hook_complete?(def_node, side, qualified_prefix)
          side == :singleton && Scope::DiscoveryIndex::MIXIN_HOOK_NAMES.include?(def_node.name) &&
            !constant?(def_node.receiver) &&
            !read_hook(def_node, qualified_prefix).every
        end

        def constant?(node) = node.is_a?(Prism::ConstantReadNode) || node.is_a?(Prism::ConstantPathNode)

        # A hook defined on `X.singleton_class` (`Tpl.singleton_class.class_eval { def included(base) … }`, or a
        # definer there naming a hook or a computed name) is one this walk does not read: every name on each module
        # `X` (a constant, or `self`) may be.
        def singleton_hook(node, name, arguments, target, qualified_prefix, tables)
          return unless target.is_a?(Prism::CallNode) && target.name == :singleton_class && target.arguments.nil?
          return unless Scan.definer?(name) ? defines_hook?(name, arguments) : defines_hook_in?(node.block)

          owner = target.receiver
          owners = if self_target?(owner) then [qualified_prefix.join("::")]
                   elsif constant?(owner) then ScopeIndexer.constant_receiver_candidates(owner, qualified_prefix)
                   else []
                   end
          owners.each { |each| install(tables, each, WILDCARD) unless each.empty? }
        end

        def defines_hook?(name, arguments)
          names = Scan.definer_names(name, arguments)
          names.nil? || names.any? { |each| Scope::DiscoveryIndex::MIXIN_HOOK_NAMES.include?(each.to_sym) }
        end

        def defines_hook_in?(block)
          return false unless block.is_a?(Prism::BlockNode)

          Source::NodeWalker.each(block) do |inner|
            return true if inner.is_a?(Prism::DefNode) && Scope::DiscoveryIndex::MIXIN_HOOK_NAMES.include?(inner.name)

            next unless inner.is_a?(Prism::CallNode)

            name, arguments, = spelled(inner)
            return true if name.nil? || (Scan.definer?(name) && defines_hook?(name, arguments))
          end
          false
        end

        def read_hook(def_node, qualified_prefix)
          reading = new_reading
          params = hook_params(def_node)
          if params.nil?
            reading.every = true
          else
            Scan.scan(def_node.body, Context.new(params: params, self_base: false, prefix: qualified_prefix), reading)
          end
          reading
        end

        # The hook's parameter names, or nil unless each is a plain required or optional positional.
        def hook_params(def_node)
          parameters = def_node.parameters
          return [].freeze if parameters.nil?
          return nil if parameters.rest || !parameters.posts.empty? || !parameters.keywords.empty? ||
                        parameters.keyword_rest || parameters.block

          positional = parameters.requireds + parameters.optionals
          return nil unless positional.all? { |each| each.respond_to?(:name) && each.name }

          positional.map(&:name).freeze
        end

        # `[name, arguments, self]` of a call, through its reflective spelling ({Source::ReflectiveCall}): the name is
        # nil when no literal fixes it, and so is the argument list when a splat hides where it starts.
        def spelled(node)
          invocation = Source::ReflectiveCall.invocation(node)
          return [node.name, node.arguments&.arguments || [], node.receiver] unless invocation

          arguments = Source::ReflectiveCall.argument_nodes(invocation)
          [arguments && invocation.method_name, arguments || [], invocation.self_node]
        end

        def self_target?(target) = target.nil? || target.is_a?(Prism::SelfNode) || target == :implicit

        def literal(node)
          node.unescaped if node.is_a?(Prism::SymbolNode) || node.is_a?(Prism::StringNode)
        end

        def new_reading = Reading.new(Set.new, [], false)

        # A {Reading} of `names`, or of every name when they are nil.
        def reading_of(names)
          reading = new_reading
          names ? names.each { |each| add(reading, each) } : reading.every = true
          reading
        end

        def add(reading, name) = reading.names << name.to_s

        def merge(reading, other)
          reading.names.merge(other.names)
          reading.mixins.concat(other.mixins)
          reading.every ||= other.every
        end

        # Files a {Reading} on `owner`: its names under `kind`, its mixins, and `"*"` under `kind` when some part was
        # unread.
        def file(tables, owner, reading, kind)
          reading.names.each { |name| entry(tables, owner, kind, name) }
          reading.mixins.uniq.each { |name| entry(tables, owner, Scope::DiscoveryIndex::ENVELOPE_HOOK_MIXIN_KIND, name) }
          entry(tables, owner, kind, WILDCARD) if reading.every
        end

        def install(tables, owner, name)
          entry(tables, owner, Scope::DiscoveryIndex::ENVELOPE_HOOK_INSTALLS_KIND, name.to_s)
        end

        def literal_defines(tables, owner, names)
          names.each { |name| entry(tables, owner, Scope::DiscoveryIndex::ENVELOPE_LITERAL_DEFINES_KIND, name.to_s) }
        end

        def entry(tables, owner, kind, name)
          ScopeIndexer.record_envelope(tables.envelopes, owner, [kind, name], Source::ParameterEnvelope::OPAQUE)
        end

        private_class_method :complete?, :hook_complete?, :constant?, :singleton_hook, :defines_hook?,
                             :defines_hook_in?, :read_hook, :hook_params, :file, :install, :literal_defines, :entry
      end
    end
  end
end
