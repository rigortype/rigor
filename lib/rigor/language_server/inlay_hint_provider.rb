# frozen_string_literal: true

require "prism"

require_relative "buffer_resolution"
require_relative "line_index"
require_relative "editor_settings"
require_relative "../reflection"
require_relative "../type"
require_relative "../inference/scope_indexer"
require_relative "../sig_gen/inferred_return"
require_relative "../sig_gen/type_elaborator"
require_relative "../effects/object_effects"

module Rigor
  module LanguageServer
    # Issue #2727 — answers `textDocument/inlayHint` with what Rigor infers, on the open buffer's current text and the
    # warm project context the hover provider types positions on (the same `seeded_scope_for` + `ScopeIndexer` chain).
    #
    # A hint is a claim about the program, so it is withheld wherever the claim could be wrong or empty: a type that is
    # `Dynamic` or carries a `Dynamic` member anywhere, a type the source already spells, a parameter name the argument
    # already says. The kinds, and when each is suppressed, are specified in `docs/internal-spec/language-server.md`
    # § "Inlay hints".
    class InlayHintProvider
      include BufferResolution

      # The kind names, as the client's `inlayHints` setting map and `.rigor.yml`'s `lsp.inlay_hints` (snake-cased)
      # spell them, with the value a kind takes when neither side sets it. Every kind is on (#3493): a repeated request
      # on an unchanged buffer is answered from the position-index cache without re-typing the file, and the loop
      # answers a request the client cancelled, or edited its document behind, without running it.
      DEFAULT_KINDS = {
        "variableTypes" => true,
        "blockParameterTypes" => true,
        "returnTypes" => true,
        "parameterNames" => true
      }.freeze

      # LSP `InlayHintKind`.
      KIND_TYPE = 1
      KIND_PARAMETER = 2

      # A union of more members than this besides `nil` is shortened with a `| …`; `nil` is always shown.
      UNION_BUDGET = 3

      # A label longer than this many characters is cut with a `…`, its trailing `?` or `| nil` kept.
      LABEL_BUDGET = 100

      # The kinds `settings` switches on: each kind's value in its `inlayHints` map, or the kind's default.
      #
      # @param settings — the effective {EditorSettings}.
      # @return a Set of kind names.
      def self.enabled_kinds(settings)
        switches = settings.inlay_hints
        DEFAULT_KINDS.filter_map { |kind, default| kind if switches.fetch(kind, default) }.to_set
      end

      def initialize(buffer_table:, project_context:)
        @buffer_table = buffer_table
        @project_context = project_context
      end

      # @param range — the LSP `Range` the client shows; only hints whose position lies inside it are returned.
      # @param settings — the effective {EditorSettings}: the editor's, merged with the project's switches.
      # @return an Array of LSP `InlayHint`s, empty when the buffer is not open, is out of sync, does not parse, or
      #   every kind is switched off.
      def provide(uri:, range:, settings: EditorSettings::DEFAULT)
        path, entry = buffer_for(uri)
        return [] if entry.nil?

        kinds = InlayHintProvider.enabled_kinds(settings)
        return [] if kinds.empty?

        return [] unless parses_cleanly?(path, entry)

        @project_context.with_scope_index(path, entry) do |position|
          # The nodes come from the parse the index was built over, which is the one that keys it.
          parse_result = position.parse_result
          Collector.new(index: position.index, kinds: kinds, range: range, environment: position.scope.environment,
                        comments: parse_result.comments, line_index: LineIndex.new(entry.bytes))
                   .collect(parse_result.value)
        end
      end

      # One walk over a parsed buffer. It visits every node, so the locals bound before the requested range are known,
      # but types only the nodes inside the range.
      class Collector # rubocop:disable Metrics/ClassLength
        # Right-hand sides whose type the source already spells.
        LITERAL_NODES = [
          Prism::IntegerNode, Prism::FloatNode, Prism::RationalNode, Prism::ImaginaryNode,
          Prism::StringNode, Prism::InterpolatedStringNode, Prism::XStringNode, Prism::InterpolatedXStringNode,
          Prism::SymbolNode, Prism::InterpolatedSymbolNode,
          Prism::RegularExpressionNode, Prism::InterpolatedRegularExpressionNode,
          Prism::TrueNode, Prism::FalseNode, Prism::NilNode,
          Prism::ArrayNode, Prism::HashNode, Prism::RangeNode, Prism::LambdaNode
        ].freeze

        # Assignments whose value is their right-hand side, read through in a chained assignment (`a = @a = []`).
        WRITE_NODES = [
          Prism::LocalVariableWriteNode, Prism::InstanceVariableWriteNode, Prism::ClassVariableWriteNode,
          Prism::GlobalVariableWriteNode, Prism::ConstantWriteNode, Prism::ConstantPathWriteNode
        ].freeze

        # Calls that answer their receiver or a copy of it: `+''`, `-''`, `[].dup` (the object-effects table's
        # `literal_copies` projection).
        COPYING_CALLS = Ractor.make_shareable(Rigor::Effects::ObjectEffects.selector_set(:literal_copies))

        # Calls whose positional arguments are another method's, so the callee's own parameter names mislead.
        FORWARDING_CALLS = %i[send public_send __send__].freeze

        # A method called by name: not `[]`, `[]=`, an attribute writer (`x=`) or an operator, whose arguments the
        # source does not write as a parenthesised list.
        PLAIN_METHOD_NAME = /\A[A-Za-z_][A-Za-z0-9_]*[?!]?\z/

        SCOPE_NODES = [Prism::ClassNode, Prism::ModuleNode, Prism::ProgramNode].freeze

        # An rbs-inline annotation: a method type (`#:`) or an `@rbs` tag.
        INLINE_ANNOTATION = /\A#(?::|\s*@rbs\b)/

        def initialize(index:, kinds:, range:, environment:, comments:, line_index:)
          @index = index
          @line_index = line_index
          # 1-based line => the text of the comment that line holds.
          @comments = comments.to_h { |comment| [comment.location.start_line, comment.location.slice] }
          @kinds = kinds
          @environment = environment
          @start = position_tuple(range[:start])
          @end = position_tuple(range[:end])
          @hints = []
          @singleton_class_depth = 0
          @loop_depth = 0
          @kernel_loop_depth = 0
          @after_for = false
        end

        def collect(root)
          visit(root, Set.new)
          @hints.sort_by { |hint| [hint[:position][:line], hint[:position][:character]] }
        end

        private

        def visit(node, bound)
          case node
          when Prism::SingletonClassNode then visit_singleton_class(node)
          when *SCOPE_NODES then in_scope { visit_children(node, Set.new) }
          when Prism::DefNode then visit_def(node)
          when Prism::BlockNode, Prism::LambdaNode then visit_block(node, bound)
          when Prism::WhileNode, Prism::UntilNode then in_loop { visit_children(node, bound) }
          when Prism::ForNode then visit_for(node, bound)
          when Prism::LocalVariableWriteNode then visit_local_write(node, bound)
          when Prism::LocalVariableTargetNode,
               Prism::LocalVariableOperatorWriteNode, Prism::LocalVariableOrWriteNode, Prism::LocalVariableAndWriteNode
            bound << node.name
            visit_children(node, bound)
          when Prism::CallNode then visit_call(node, bound)
          else
            visit_children(node, bound)
          end
        end

        def visit_call(node, bound)
          parameter_name_hints(node) if @kinds.include?("parameterNames")
          return visit_children(node, bound) unless kernel_loop?(node)

          @kernel_loop_depth += 1
          begin
            visit_children(node, bound)
          ensure
            @kernel_loop_depth -= 1
          end
        end

        # `loop do … end` on the implicit receiver: Kernel#loop, whose block the engine types without a back edge
        # (#2925), so a local the body rebinds can be typed as its value before the loop on every pass. No type hint at
        # all is placed inside one.
        def kernel_loop?(node)
          node.name == :loop && node.receiver.nil? && node.block.is_a?(Prism::BlockNode)
        end

        # A local a `for` body writes, and one assigned from that, could be typed as the values of the first iterations
        # after the loop too (#3343); the body has a rebind fixpoint now (#4492), but what a body-first local holds is
        # not checked against it. From the first `for` on, the rest
        # of the scope withholds value-precise type hints ({#describe}); inside the body, {#in_loop} already does.
        def visit_for(node, bound)
          in_loop { visit_children(node, bound) }
          @after_for = true
        end

        # A `def` body or a class, module or file body: a local scope, with no `for` seen yet.
        def in_scope
          saved = @after_for
          @after_for = false
          yield
        ensure
          @after_for = saved
        end

        def visit_children(node, bound)
          node.compact_child_nodes.each { |child| visit(child, bound) }
        end

        # `class << self`: a `def` inside adds a singleton method, which {#owner} would read as an instance one, so no
        # return hint is placed there.
        def visit_singleton_class(node)
          @singleton_class_depth += 1
          visit_children(node, Set.new)
        ensure
          @singleton_class_depth -= 1
        end

        # A `def` opens a scope that sees none of the enclosing locals; its parameters are its first bindings.
        def visit_def(node)
          return_type_hint(node) if @kinds.include?("returnTypes") && @singleton_class_depth.zero?
          bound = Set.new
          bind_parameters(node.parameters, bound)
          in_scope { visit_children(node, bound) }
        end

        # A loop or block body runs more than once, and the engine's answer for a local carried around it can be a value
        # the first iterations reach rather than every value (#1220, #2925):
        # `i = 0; while i < 10; j = i + 1; i = j; end` types `j` as `1 | 2 | 3`. Inside one, at any depth, a type hint
        # that pins values is withheld ({#describe}).
        def in_loop
          @loop_depth += 1
          yield
        ensure
          @loop_depth -= 1
        end

        # A block sees the enclosing locals, and the ones it introduces are its own. Its parameters are inside it.
        def visit_block(node, bound)
          in_loop { visit_block_body(node, bound) }
        end

        def visit_block_body(node, bound)
          inner = bound.dup
          params = node.parameters
          params = params.parameters if params.is_a?(Prism::BlockParametersNode)
          block_parameter_hints(params) if params.is_a?(Prism::ParametersNode) && @kinds.include?("blockParameterTypes")
          bind_parameters(params, inner)
          if node.parameters.is_a?(Prism::BlockParametersNode)
            node.parameters.locals.each { |local| inner << local.name }
          end
          visit_children(node, inner)
        end

        def bind_parameters(params, bound)
          return unless params.is_a?(Prism::ParametersNode)

          walk = lambda do |n|
            bound << n.name if n.respond_to?(:name) && n.class.name.end_with?("ParameterNode") && n.name
            n.compact_child_nodes.each(&walk)
          end
          walk.call(params)
        end

        def visit_local_write(node, bound)
          first = !bound.include?(node.name)
          bound << node.name
          type_hint(node.name_loc, node) if first && @kinds.include?("variableTypes") && !obvious?(node.value)
          visit_children(node, bound)
        end

        # A right-hand side whose type the source already spells: a literal, `X.new` on a constant, a copy of one
        # (`+''`, `[].dup`), or one of those reached through a chained assignment (`a = @a = []`).
        def obvious?(value)
          value = value.value while WRITE_NODES.any? { |klass| value.is_a?(klass) }
          return true if LITERAL_NODES.any? { |klass| value.is_a?(klass) }
          return false unless value.is_a?(Prism::CallNode)
          return obvious?(value.receiver) if COPYING_CALLS.include?(value.name)

          value.name == :new &&
            (value.receiver.is_a?(Prism::ConstantReadNode) || value.receiver.is_a?(Prism::ConstantPathNode))
        end

        # `x = value` → `x: T`, where `T` is what hover shows on `x`.
        def type_hint(location, node)
          return if @kernel_loop_depth.positive? || !within?(end_position(location))

          label = describe(type_of(node))
          add(location, ": #{label}", KIND_TYPE, padding_left: false) if label
        end

        # `|item|` → `item: T`: the parameter's binding at block entry, as a read of it there types.
        def block_parameter_hints(params)
          return if @kernel_loop_depth.positive?

          [*params.requireds, *params.optionals, *params.posts].each do |param|
            next unless param.respond_to?(:name) && param.name
            next unless param.is_a?(Prism::RequiredParameterNode) || param.is_a?(Prism::OptionalParameterNode)

            location = param.respond_to?(:name_loc) ? param.name_loc : param.location
            next unless within?(end_position(location))

            label = describe(safe { @index[param].local(param.name) })
            add(location, ": #{label}", KIND_TYPE, padding_left: false) if label
          end
        end

        # `def total` → `-> T`, the return `rigor sig-gen` would write, for a `def` nothing declares.
        def return_type_hint(node)
          anchor = node.rparen_loc || node.parameters&.location || node.name_loc
          return unless within?(end_position(anchor))

          label = signature_return(node)
          add(anchor, "-> #{label}", KIND_TYPE, padding_left: true) if label
        end

        def signature_return(node)
          class_name, kind = owner(node)
          return nil if class_name.nil? || (node.name == :initialize && kind == :instance)
          return nil if annotated_inline?(node) || declared?(class_name, node.name, kind, @index[node])

          inferred = safe { SigGen::InferredReturn.infer(node, @index) }
          return nil if inferred.nil? || opaque?(inferred)
          return nil if value_precise?(inferred) && contains_for?(node.body)

          rendered = SigGen::TypeElaborator.elaborate(inferred, environment: @environment).erase_to_rbs
          text = union_text(SigGen::InferredReturn.top_level_union_parts(rendered), rendered)
          capped(SigGen::InferredReturn.paren_wrap_union(text))
        end

        def contains_for?(node)
          return false if node.nil?
          return true if node.is_a?(Prism::ForNode)

          node.compact_child_nodes.any? { |child| contains_for?(child) }
        end

        # The class a `def` adds to and the side it adds to, or nil where `rigor sig-gen` writes nothing (a top-level
        # `def`, a `def` on another object).
        def owner(node)
          self_type = @index[node].self_type
          return nil unless self_type.is_a?(Type::Singleton)

          case node.receiver
          when nil then [self_type.class_name, :instance]
          when Prism::SelfNode then [self_type.class_name, :singleton]
          end
        end

        # Whether the buffer annotates the `def` for rbs-inline: in the comment block right above it, or after it on its
        # first line. Read from the buffer, which the environment's inline declarations (read from disk) may lag.
        def annotated_inline?(node)
          line = node.location.start_line
          return true if @comments[line]&.match?(INLINE_ANNOTATION)

          line -= 1
          while (text = @comments[line])
            return true if text.match?(INLINE_ANNOTATION)

            line -= 1
          end
          false
        end

        def declared?(class_name, method_name, kind, scope)
          definition =
            if kind == :singleton
              Reflection.singleton_method_definition(class_name, method_name, scope: scope)
            else
              Reflection.instance_method_definition(class_name, method_name, scope: scope)
            end
          !definition.nil?
        rescue StandardError
          true
        end

        # `resize(10, 20)` → `width: 10, height: 20`, for positional arguments whose name every applicable overload
        # agrees on.
        def parameter_name_hints(call)
          args = positional_arguments(call)
          return if args.nil? || args.size < 2
          return if FORWARDING_CALLS.include?(call.name) || !PLAIN_METHOD_NAME.match?(call.name)
          return unless args.any? { |arg| within?(start_position(arg.location)) }

          names = callee_parameter_names(call, args.size)
          return if names.nil?

          args.each_with_index do |arg, i|
            name = names[i]
            next if name.nil? || !within?(start_position(arg.location)) || spelled_as?(arg, name)

            add_before(arg.location, "#{name}:", KIND_PARAMETER)
          end
        end

        # The positional arguments, or nil when their positions are not known (a splat, `...`) or there are none.
        def positional_arguments(call)
          list = call.arguments&.arguments
          return nil if list.nil?
          return nil if list.any? { |arg| arg.is_a?(Prism::SplatNode) || arg.is_a?(Prism::ForwardingArgumentsNode) }

          list.reject { |arg| arg.is_a?(Prism::KeywordHashNode) || arg.is_a?(Prism::BlockArgumentNode) }
        end

        def spelled_as?(arg, name)
          (arg.is_a?(Prism::LocalVariableReadNode) || arg.is_a?(Prism::CallNode)) && arg.name == name
        end

        # Per positional argument, the name every overload that accepts `count` positional arguments gives that
        # position; nil at a position where they disagree, the overload names none, or a rest takes it.
        def callee_parameter_names(call, count)
          definition = callee_definition(call)
          return nil if definition.nil?

          slots = definition.method_types.filter_map { |method_type| positional_slots(method_type, count) }
          return nil if slots.empty?

          Array.new(count) do |i|
            names = slots.map { |slot| slot[i] }.uniq
            names.size == 1 ? names.first : nil
          end
        end

        # The parameter name each of `count` positional arguments binds to under `method_type`, as Ruby distributes
        # them (required, then optional while arguments remain beyond the trailing ones, then the rest, then the
        # trailing); nil when the overload does not take `count` positional arguments.
        def positional_slots(method_type, count)
          func = method_type.type
          return nil unless func.respond_to?(:required_positionals)

          required = func.required_positionals
          trailing = func.trailing_positionals
          spare = count - required.size - trailing.size
          return nil if spare.negative? || (func.rest_positionals.nil? && spare > func.optional_positionals.size)

          optional = func.optional_positionals.first(spare)
          [*required, *optional].map(&:name) + Array.new(spare - optional.size) + trailing.map(&:name)
        end

        # The callee's RBS definition when the receiver's type names one class; nil through `Dynamic`, a union, or a
        # receiver no RBS declares.
        def callee_definition(call)
          receiver = call.receiver
          scope = receiver ? @index[receiver] : @index[call]
          receiver_type = safe { receiver ? scope.type_of(receiver) : scope.self_type }
          lookup(receiver_type, call.name, scope)
        rescue StandardError
          nil
        end

        def lookup(type, method_name, scope)
          case type
          when Type::Singleton then Reflection.singleton_method_definition(type.class_name, method_name, scope: scope)
          when Type::Refined, Type::Difference then lookup(type.base, method_name, scope)
          else
            class_name = nominal_class_name(type)
            class_name && Reflection.instance_method_definition(class_name, method_name, scope: scope)
          end
        end

        def nominal_class_name(type)
          case type
          when Type::Nominal then type.class_name
          when Type::Constant then type.value.class.name
          when Type::Tuple then "Array"
          when Type::HashShape then "Hash"
          end
        end

        def type_of(node)
          safe { @index[node].type_of(node) }
        end

        # The type as hover and `rigor type-of` describe it, its union shortened and the label capped
        # ({#union_text}, {#capped}); nil for a type that claims nothing, or one that pins values inside a loop or
        # block ({#in_loop}) or after a `for` ({#visit_for}).
        def describe(type)
          return nil if type.nil? || opaque?(type)
          return nil if (@loop_depth.positive? || @after_for) && value_precise?(type)

          described = type.describe
          parts = type.is_a?(Type::Union) ? type.members.map(&:describe) : [described]
          capped(union_text(parts, described))
        end

        # `full`, a type written whole, given its top-level union `parts`: {#shortened} when the union is over budget,
        # and with `nil` moved last when {#capped} will cut it, so the cut keeps `nil`; `full` otherwise.
        def union_text(parts, full)
          shortened = shortened(parts)
          return shortened if shortened
          return full unless full.length > LABEL_BUDGET && parts.include?("nil") && !full.end_with?("?", " | nil")

          [*parts.reject { |part| part == "nil" }, "nil"].join(" | ")
        end

        # A union's members over {UNION_BUDGET} besides `nil`, as the first {UNION_BUDGET}, a `…` and `nil` when it is a
        # member, so an optional value never reads as non-optional (hover writes `nil` last too). Nil when the union is
        # within the budget.
        def shortened(parts)
          others = parts.reject { |part| part == "nil" }
          return nil if others.size <= UNION_BUDGET

          [*others.first(UNION_BUDGET), "…", *("nil" if parts.include?("nil"))].join(" | ")
        end

        # A label over {LABEL_BUDGET} characters, cut with a `…` before its trailing `?`, `| nil` or `| nil)`, which
        # stay: the cut never hides that the value can be nil.
        def capped(label)
          return label if label.length <= LABEL_BUDGET

          tail = label[/(?:\?| \| nil\)?)\z/].to_s
          "#{label[0, LABEL_BUDGET - tail.length - 1]}…#{tail}"
        end

        # Whether the type pins values rather than a class: a literal, a bounded integer or float range, or a type
        # carrying one as a union member, element or type argument. `Integer` and `String` do not.
        def value_precise?(type)
          case type
          when Type::Constant then true
          when Type::IntegerRange, Type::FloatRange then !type.universal?
          when Type::Union then type.members.any? { |member| value_precise?(member) }
          when Type::Tuple then type.elements.any? { |element| value_precise?(element) }
          when Type::HashShape then type.pairs.each_value.any? { |value| value_precise?(value) }
          when Type::Nominal then type.type_args.any? { |arg| value_precise?(arg) }
          when Type::Refined, Type::Difference then value_precise?(type.base)
          else false
          end
        end

        # True when the type is `top` / `bot`, or carries a `Dynamic` anywhere: as itself, a union member or a type
        # argument, a generic the engine left without arguments included. Read off the rendered forms, so whatever the
        # carrier, a hint never says `untyped` or `Dynamic`.
        def opaque?(type)
          # `Dynamic` is tested with `Top` (ADR-130 WD2's outer-type family test); either way it is opaque.
          return true if type.is_a?(Type::Dynamic) || type.is_a?(Type::Top) || type.is_a?(Type::Bot)

          elaborated = SigGen::TypeElaborator.elaborate(type, environment: @environment)
          "#{type.describe} #{elaborated.erase_to_rbs}".match?(/\b(?:untyped|Dynamic)\b/)
        rescue StandardError
          true
        end

        def safe
          yield
        rescue StandardError
          nil
        end

        def add(location, label, kind, padding_left:)
          @hints << { position: end_position(location), label: label, kind: kind, paddingLeft: padding_left }
        end

        def add_before(location, label, kind)
          @hints << { position: start_position(location), label: label, kind: kind, paddingRight: true }
        end

        # LSP positions: 0-based lines, UTF-16 code-unit columns, counted over the buffer as the client sent it.
        def start_position(location)
          line = location.start_line - 1
          { line: line, character: @line_index.character(line, location.start_column) }
        end

        def end_position(location)
          line = location.end_line - 1
          { line: line, character: @line_index.character(line, location.end_column) }
        end

        # Whether a hint placed at `position` lies inside the requested range, both ends included.
        def within?(position)
          point = [position[:line], position[:character]]
          (point <=> @start) >= 0 && (point <=> @end) <= 0 # rubocop:disable Style/ComparableBetween -- Arrays are not Comparable
        end

        def position_tuple(position)
          [position.fetch(:line), position.fetch(:character)]
        end
      end
    end
  end
end
