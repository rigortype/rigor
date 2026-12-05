# frozen_string_literal: true

require "prism"

require_relative "mixin_effects"
require_relative "../../scope/discovery_index"
require_relative "../../source/reflective_call"

module Rigor
  module Inference
    module ScopeIndexer
      # Issue #3581 (#3732 fix round 2) — the names a module puts on a class no table names when the class mixes it
      # in, beyond its own methods, which `Scope::ResolutionChain::ClassMixed` reads for a listed module and each
      # entry of its closure. Each is a `discovered_parameter_envelopes` entry on the module:
      #
      # - `[ENVELOPE_HOOK_INSTALLS_KIND, name]` — a mixin hook (`self.included` / `extended` / `prepended` /
      #   `inherited`, {MixinEffects.hook_def_params}) defines `name` on its parameter: a literal `define_method`,
      #   `attr_*` or `alias_method` (or its `send` spelling) on it, a `def` in a `class_eval`-family block on it, or a
      #   `def param.name`. `"*"` stands for a name the hook body does not spell (a computed name, a non-constant
      #   argument, a string eval).
      # - `[ENVELOPE_HOOK_MIXIN_KIND, name]` — such a hook includes, prepends or extends its parameter with the
      #   constant `name` (each name the constant may denote), whose own names the reader adds.
      # - `[ENVELOPE_LITERAL_DEFINES_KIND, name]` — a class or module body defines `name` under a computed spelling
      #   the walk reads: a `define_method`, `attr_*` or `alias_method` whose name is the block parameter of an
      #   iterator over a literal Symbol or String array (`%i[a b].each { |n| define_method(n) { } }`), or a string
      #   `class_eval` whose `def` names are literal or that parameter (`[:==].each { |op| class_eval("def #{op}…") }`).
      #   `"*"` stands for a computed definer the walk does not read; the reader takes a rewritten surface with no
      #   entry, or with `"*"`, as defining every name.
      #
      # `ScopeIndexer.record_def_body_evidence` calls {.record_hook} once per `def`, and {ClassMixinMarks.record}
      # calls {.record_computed} for each call outside a method body.
      module MixinInstalls
        module_function

        DEFINERS = %i[define_method attr_reader attr_writer attr_accessor attr alias_method].freeze
        MIXINS = %i[include prepend extend].freeze
        EVALS = %i[class_eval module_eval class_exec module_exec instance_eval instance_exec].freeze
        STRING_EVALS = %i[class_eval module_eval].freeze
        ITERATORS = %i[each each_with_index each_with_object map flat_map].freeze
        WILDCARD = "*"
        DEF_NAME = /\bdef\s+(?:self\.)?([A-Za-z_][A-Za-z0-9_]*[?!=]?|[^\s(;]+)/
        private_constant :DEFINERS, :MIXINS, :EVALS, :STRING_EVALS, :ITERATORS, :DEF_NAME

        # The entries a mixin hook `def_node` (on `side`, `:singleton` for its singleton context) files on the module
        # `qualified_prefix` names.
        def record_hook(def_node, side, qualified_prefix, tables)
          return if side != :singleton || qualified_prefix.empty? || def_node.body.nil?

          params = MixinEffects.hook_def_params(def_node)
          return if params.nil? || params.empty?

          owner = qualified_prefix.join("::")
          Source::NodeWalker.each(def_node.body) do |node|
            if node.is_a?(Prism::DefNode)
              install(tables, owner, node.name) if parameter?(node.receiver, params)
            elsif node.is_a?(Prism::CallNode)
              name, arguments, target = spelled(node)
              hook_call(tables, owner, node, name, arguments, qualified_prefix) if parameter?(target, params)
            end
          end
        end

        # The `[ENVELOPE_LITERAL_DEFINES_KIND, …]` entries of a call outside a method body, on the class `self` is
        # there (`qualified_prefix`).
        def record_computed(node, qualified_prefix, tables, root)
          return if qualified_prefix.empty?

          name, arguments, target = spelled(node)
          return unless target.nil? || target.is_a?(Prism::SelfNode) || target == :implicit

          owner = qualified_prefix.join("::")
          return literal_defines(tables, owner, [WILDCARD]) if name.nil?

          names = computed_names(node, name, arguments, root)
          literal_defines(tables, owner, names) if names
        end

        # `[name, arguments, self]` of a call, through its reflective spelling ({Source::ReflectiveCall}): the name is
        # nil when no literal fixes it, and so is the argument list when a splat hides where it starts.
        def spelled(node)
          invocation = Source::ReflectiveCall.invocation(node)
          return [node.name, node.arguments&.arguments || [], node.receiver] unless invocation

          arguments = Source::ReflectiveCall.argument_nodes(invocation)
          [arguments && invocation.method_name, arguments || [], invocation.self_node]
        end

        def hook_call(tables, owner, node, name, arguments, qualified_prefix)
          return install(tables, owner, WILDCARD) if name.nil?

          if DEFINERS.include?(name)
            (definer_names(name, arguments) || [WILDCARD]).each { |each| install(tables, owner, each) }
          elsif MIXINS.include?(name)
            hook_mixins(tables, owner, arguments, qualified_prefix)
          elsif EVALS.include?(name)
            eval_body(tables, owner, node, qualified_prefix)
          end
        end

        def hook_mixins(tables, owner, arguments, qualified_prefix)
          arguments.each do |argument|
            names = ScopeIndexer.constant_receiver_candidates(argument, qualified_prefix)
            next install(tables, owner, WILDCARD) if names.empty?

            names.each { |each| entry(tables, owner, Scope::DiscoveryIndex::ENVELOPE_HOOK_MIXIN_KIND, each) }
          end
        end

        # A `class_eval`-family call on the hook's parameter: the `def`s and receiverless definers of its block, or
        # every name for a string (or any other unread) eval.
        def eval_body(tables, owner, node, qualified_prefix)
          block = node.block
          return install(tables, owner, WILDCARD) unless block.is_a?(Prism::BlockNode)

          Source::NodeWalker.each(block) do |inner|
            if inner.is_a?(Prism::DefNode)
              install(tables, owner, inner.name)
            elsif inner.is_a?(Prism::CallNode)
              name, arguments, target = spelled(inner)
              next unless target.nil? || target.is_a?(Prism::SelfNode) || target == :implicit

              hook_call(tables, owner, inner, name, arguments, qualified_prefix) unless EVALS.include?(name)
            end
          end
        end

        # The literal names a definer call spells, or nil when one is computed.
        def definer_names(name, arguments)
          spelled = name == :alias_method ? arguments.first(1) : arguments
          spelled = spelled.first(1) if name == :define_method
          names = spelled.map { |argument| literal(argument) }
          return nil if names.empty? || names.any?(&:nil?)

          names.flat_map { |each| writer_names(name, each) }
        end

        def writer_names(name, each)
          case name
          when :attr_writer then ["#{each}="]
          when :attr_accessor then [each, "#{each}="]
          else [each]
          end
        end

        # The names a computed definer outside a method body spells, `[WILDCARD]` when the walk cannot read it, or nil
        # when it is no computed definer.
        def computed_names(node, name, arguments, root)
          if DEFINERS.include?(name)
            return nil if definer_names(name, arguments)

            iterated_names(arguments.first, node, root) || [WILDCARD]
          elsif STRING_EVALS.include?(name) && node.block.nil? && !arguments.empty?
            string_def_names(arguments.first, node, root) || [WILDCARD]
          end
        end

        # The literal elements of the array an enclosing iterator walks, when `argument` is that iterator's block
        # parameter.
        def iterated_names(argument, node, root)
          return nil unless argument.is_a?(Prism::LocalVariableReadNode)

          call = iterator_of(argument.name, node, root)
          call && literal_elements(call.receiver)
        end

        # The names of the `def`s a string eval spells: literal, or the iterated parameter interpolated.
        def string_def_names(argument, node, root)
          case argument
          when Prism::StringNode then text(argument).scan(DEF_NAME).flatten.uniq
          when Prism::InterpolatedStringNode then interpolated_def_names(argument, node, root)
          end
        end

        def interpolated_def_names(argument, node, root)
          parts = flat_parts(argument)
          names = []
          parts.each_with_index do |part, index|
            next if part.is_a?(String)

            previous = parts[index - 1] if index.positive?
            next unless previous.is_a?(String) && previous.match?(/\bdef\s+(?:self\.)?\z/)

            iterated = iterated_names(part, node, root)
            return nil if iterated.nil?

            names.concat(iterated)
          end
          strings = parts.grep(String)
          strings = strings.map(&:b) unless joinable?(strings)
          names.concat(strings.join.scan(DEF_NAME).flatten)
          names.empty? ? nil : names.uniq
        end

        # Whether the literal parts join as they are: each valid, and every non-ASCII part in one encoding.
        def joinable?(strings)
          strings.all?(&:valid_encoding?) && strings.reject(&:ascii_only?).map(&:encoding).uniq.size <= 1
        end

        # A string literal's text, read as bytes when it is not valid in its encoding (`"\xff def a; end"`), as the
        # refine census reads it, so the scan never raises.
        def text(node)
          value = node.unescaped
          value.valid_encoding? ? value : value.b
        end

        # An interpolated string's parts in source order, its nested string literals (a heredoc interpolated into it,
        # as `"\#{<<-"begin;"}"` spells) spliced in: Strings for the literal text, nodes for each other interpolation.
        def flat_parts(node)
          node.parts.flat_map do |part|
            case part
            when Prism::StringNode then [text(part)]
            when Prism::EmbeddedStatementsNode
              statements = part.statements&.body || []
              inner = statements.first if statements.size == 1
              if inner.is_a?(Prism::StringNode) || inner.is_a?(Prism::InterpolatedStringNode)
                inner.is_a?(Prism::StringNode) ? [text(inner)] : flat_parts(inner)
              else
                [inner || part]
              end
            else [part]
            end
          end
        end

        # The iterator call whose block binds `name` as a parameter, enclosing `node`.
        def iterator_of(name, node, root)
          path = path_to(root, node)
          path&.reverse_each do |ancestor|
            next unless ancestor.is_a?(Prism::CallNode) && ancestor.block.is_a?(Prism::BlockNode)

            parameters = ancestor.block.parameters&.parameters
            next unless parameters

            names = parameters.requireds.filter_map { |parameter| parameter.name if parameter.respond_to?(:name) }
            next unless names.include?(name)

            return ITERATORS.include?(ancestor.name) ? ancestor : nil
          end
          nil
        end

        def literal_elements(node)
          return nil unless node.is_a?(Prism::ArrayNode)

          names = node.elements.map { |element| literal(element) }
          names.any?(&:nil?) || names.empty? ? nil : names
        end

        def literal(node)
          node.unescaped if node.is_a?(Prism::SymbolNode) || node.is_a?(Prism::StringNode)
        end

        # The nodes from `root` down to `node`'s parent.
        def path_to(root, node)
          offset = node.location.start_offset
          path = []
          current = root
          loop do
            child = current.compact_child_nodes.find do |each|
              location = each.location
              location.start_offset <= offset && offset < location.end_offset && !each.equal?(node)
            end
            return path if child.nil?

            path << child
            current = child
          end
        end

        def parameter?(target, params)
          target.is_a?(Prism::LocalVariableReadNode) && params.include?(target.name)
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

        private_class_method :spelled, :hook_call, :hook_mixins, :eval_body, :definer_names, :writer_names,
                             :computed_names, :iterated_names, :string_def_names, :interpolated_def_names, :flat_parts,
                             :iterator_of, :literal_elements, :literal, :path_to, :parameter?, :install,
                             :literal_defines, :entry
      end
    end
  end
end
