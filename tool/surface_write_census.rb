#!/usr/bin/env ruby
# frozen_string_literal: true

# The surface-write census (ADR-137, #3774 slice S0): every site of a project that can write a method table or an
# ancestor list, classified by what the text alone says about its target and its payload.
#
#   ruby tool/surface_write_census.rb [--rows] [--json FILE] PROJECT_DIR...
#
# It needs no engine: it parses with Prism and reads nothing but the tree. It changes nothing.
#
# ## What a site is
#
# A call of a verb the verb table counts (`tool/surface_write_census/verbs.rb`), spelled or handed to a literal
# `send`; a `def` with a receiver that is not `self`; a `def` nested in a `def` or written in a block that may
# rebind `self`; a `class << expr` whose expression is not `self`. A plain `def` in a class body is not a site:
# it is the statement the tables already hold. A block-form `class_eval { … }` is not a site either; the writes
# inside the block are, with the block's receiver as their target.
#
# ## The cell of a site
#
# - **Target**, what the text says the write lands on:
#   - `attributed`: a lexical class body, a constant the project declares, a fresh class or module;
#   - `bounded`: a set the text bounds without naming one class (`self` in a method, a hook's parameter, a
#     local every write of which is a constant);
#   - `external`: a constant the project does not declare;
#   - `top`: nothing the text bounds. The classification is closed and fails closed: a receiver it does not
#     recognise is `top`.
# - **Payload**, what the write may put there: `names` (literal names, or a project module with no hook),
#   `ext-mod` (a module the project does not declare), `every` (a computed name, a string, a module that is not
#   a constant, or a project module with a hook).
# - **Kind**, where it lands on the chain: `table`, `prepend`, `include`, `extend` (an `include` on the
#   receiver's singleton side), `objsingleton` (the singleton class of an object that is not known to be a
#   class), `streval` (a `table` write whose text is a string).
#
# These are the census's own coarse classes. ADR-137's target lattice is finer (`Exact`, `Sub`, `Inst`, `Fresh`,
# `Ext`, `Mixers`, `Top`); the classifier that files rows in it is slice S1.
#
# ## Limits
#
# - Constants resolve by suffix against the names the given project declares, not by Ruby's lookup.
# - A local's writes are read without flow: one opaque write makes it `top`.
# - The block parameter of a `tap` / `then` whose receiver has no bound is classed `bounded`, not `top`: its
#   target reads `blockparam(tap/then:TOP(…))` and `Row#target_class` looks for `TOP` at the start. "Fails
#   closed" does not hold for that one shape until slice S1 of #3774 replaces these classes.
# - `--rows` prints the `top` rows only. `--json` writes every row.
# - A `Top × Every` count is reported twice: as classified, and after dropping `include` / `prepend` / `extend`
#   calls whose argument cannot be a module by its syntax (a string, a number, `X.new`), which are other
#   methods of the same name (`String#prepend`).
#
# `spec/tool/surface_write_census_spec.rb` pins the classification on small programs, and
# `spec/integration/surface_write_witness_spec.rb` holds it to the cell each witness fixture states.

require "json"
require "prism"

require_relative "surface_write_census/verbs"

module SurfaceWriteCensus
  ANCESTRY = %i[include prepend extend].freeze
  NAMED = %i[define_method define_singleton_method attr attr_reader attr_writer attr_accessor alias_method
             remove_method undef_method].freeze
  OPENERS = %i[class_eval module_eval class_exec module_exec instance_eval instance_exec].freeze
  OBJECT_OPENERS = %i[instance_eval instance_exec].freeze
  SEND = %i[send __send__ public_send].freeze
  COUNTED = (ANCESTRY + NAMED + OPENERS).freeze
  HOOKS = %i[included extended prepended inherited append_features prepend_features extend_object method_added
             singleton_method_added const_missing].freeze
  MIXIN_HOOKS = %i[included extended prepended append_features prepend_features extend_object].freeze
  # Calls whose block runs with the caller's `self`: plain closures over core iteration.
  CLOSURE_CALLS = %i[each each_with_index each_with_object map flat_map collect select reject filter times tap then
                     yield_self loop each_key each_value each_pair upto downto step reverse_each each_slice each_cons
                     inject reduce find detect any? all? none? group_by partition sort_by min_by max_by zip
                     synchronize fetch catch lambda proc].freeze
  FACTORIES = %w[Class Module Struct Data].freeze
  CLASS_FACTORIES = %w[Class Module].freeze
  SELF_FRAMES = %i[def class module sclass program].freeze
  TEST_PATHS = %r{(^|/)(spec|test|tests|features|vendor|db|bench|benchmark|benchmarks|examples?|qa|docs?|sample|
                        samples|script|tasks|templates?|fixtures?)/}x
  TARGET_CLASSES = %w[attributed bounded external top].freeze
  PAYLOAD_CLASSES = %w[names ext-mod every].freeze
  NOT_A_MODULE = /TOPMOD\((String|InterpolatedString|Integer|Symbol|Array|Hash|Call:new)\)/

  Row = Struct.new(:target, :payload, :verb, :path, :line, :snippet, :names) do
    def target_class
      case target
      when /\ATOP|BLOCKSELF|toplevel-def|obj\(TOP|singleton_of\(TOP|sclass\(TOP/ then "top"
      when /\Alexical|\Aexact\(project|\Afresh|refinement|self-in-defined-method/ then "attributed"
      when /external/ then "external"
      else "bounded"
      end
    end

    def payload_class
      case payload
      when /TOPNAME|TOPMOD|HOOKED/ then "every"
      when /external/ then "ext-mod"
      else "names"
      end
    end

    def kind
      spelled = verb.to_s
      if target.start_with?("obj(", "sclass(", "singleton_of(") ||
         spelled.start_with?("def recv", "class<<", "define_singleton_method")
        "objsingleton"
      elsif spelled.start_with?("prepend") then "prepend"
      elsif spelled.start_with?("include") then "include"
      elsif spelled.start_with?("extend") then "extend"
      elsif spelled.include?("eval") || spelled.include?("exec") then "streval"
      else "table"
      end
    end

    def cell = "#{target_class}/#{payload_class}/#{kind}"

    # An `include` / `prepend` / `extend` whose argument cannot be a module by its syntax.
    def not_a_mixin? = payload.match?(NOT_A_MODULE)
  end

  Census = Struct.new(:files, :rows, :computed_sends, :string_evals, :hook_calls, :hooked_modules, :modules,
                      :classes) do
    def cells = rows.group_by { |row| [row.target_class, row.payload_class] }.transform_values(&:size)

    def top_rows = rows.select { |row| row.target_class == "top" }

    def top_kinds
      top_rows.group_by { |row| "#{row.kind}/#{row.payload_class}" }.transform_values(&:size).sort.to_h
    end

    # The `Top × Every` rows that survive the argument-kind exclusion.
    def unbounded_rows = top_rows.select { |row| row.payload_class == "every" && !row.not_a_mixin? }

    def to_h
      { files: files, rows: rows.map(&:to_a), computed_sends: computed_sends, string_evals: string_evals,
        hook_calls: hook_calls, hooked_modules: hooked_modules, modules: modules, classes: classes,
        top_kinds: top_kinds.map { |kind, count| "#{kind}=#{count}" }.join(" ") }
    end
  end

  def self.constant?(node) = node.is_a?(Prism::ConstantReadNode) || node.is_a?(Prism::ConstantPathNode)
  def self.constant_name(node) = node.slice.delete_prefix("::")
  def self.literal_name?(node) = node.is_a?(Prism::SymbolNode) || node.is_a?(Prism::StringNode)
  def self.node_kind(node) = node.class.name.split("::").last.delete_suffix("Node")

  def self.factory_new?(node, factories = CLASS_FACTORIES)
    node.is_a?(Prism::CallNode) && node.name == :new && constant?(node.receiver) &&
      factories.include?(constant_name(node.receiver))
  end

  def self.required_names(parameters)
    return [] unless parameters.is_a?(Prism::BlockParametersNode) && parameters.parameters

    parameters.parameters.requireds.select { |param| param.respond_to?(:name) }.map(&:name)
  end

  # Pass 1: what the project declares, by full lexical name (the nesting joined; an approximation).
  class Declarations < Prism::Visitor
    attr_reader :modules, :classes, :hooked, :hook_call_sites, :constant_aliases, :module_names

    def initialize
      @nest = []
      @modules = {}
      @classes = {}
      @hooked = Hash.new { |hash, key| hash[key] = [] }
      @hook_call_sites = []
      @constant_aliases = {}
      @module_names = Hash.new { |hash, key| hash[key] = [] }
      @defs = []
      super
    end

    def visit_module_node(node)
      @nest.push(SurfaceWriteCensus.constant_name(node.constant_path))
      @modules[@nest.join("::")] = true
      super
      @nest.pop
    end

    def visit_class_node(node)
      @nest.push(SurfaceWriteCensus.constant_name(node.constant_path))
      @classes[@nest.join("::")] = node.superclass&.slice
      super
      @nest.pop
    end

    def visit_def_node(node)
      owner = @nest.join("::")
      @hooked[owner] << "hook:#{node.name}" if HOOKS.include?(node.name)
      @module_names[owner] << node.name.to_s if node.receiver.nil? && @defs.empty?
      @defs.push(node)
      super
      @defs.pop
    end

    def visit_constant_write_node(node)
      full = [*@nest, node.name.to_s].join("::")
      @constant_aliases[full] = true if SurfaceWriteCensus.constant?(node.value)
      super
    end

    def visit_call_node(node)
      args = node.arguments&.arguments || []
      note_hooked(node, args) if @defs.empty? && (node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode))
      note_hook_call(node, args)
      super
    end

    def declared?(name) = suffix_match?(@modules, name) || suffix_match?(@classes, name)
    def aliased?(name) = suffix_match?(@constant_aliases, name)
    def suffix_match?(table, name) = table.any? { |key, _| key == name || key.end_with?("::#{name}") }

    def either_suffix(table, name)
      table.select { |key, _| key == name || key.end_with?("::#{name}") || name.end_with?("::#{key}") }
    end

    private

    def note_hooked(node, args)
      owner = @nest.join("::")
      if node.name == :extend &&
         args.any? { |arg| SurfaceWriteCensus.constant?(arg) && arg.slice.end_with?("Concern") }
        @hooked[owner] << "concern"
      elsif %i[included prepended class_methods].include?(node.name) && node.block
        @hooked[owner] << "concern_block:#{node.name}"
      elsif node.name == :define_singleton_method && args.first.is_a?(Prism::SymbolNode) &&
            HOOKS.include?(args.first.unescaped.to_sym)
        @hooked[owner] << "dsm_hook"
      end
    end

    # An explicit call of a hook name with a receiver and an argument: the hook is not only Ruby's to call.
    def note_hook_call(node, args)
      name = if MIXIN_HOOKS.include?(node.name) && node.receiver && !args.empty? && !node.block
               node.name
             elsif SEND.include?(node.name) && args.first.is_a?(Prism::SymbolNode) &&
                   MIXIN_HOOKS.include?(args.first.unescaped.to_sym)
               args.first.unescaped.to_sym
             end
      return if name.nil?

      @hook_call_sites << [name, node.location.start_line, node.slice.lines.first.strip[0, 100]]
    end
  end

  # Pass 2: the sites of one file.
  class Sites < Prism::Visitor # rubocop:disable Metrics/ClassLength
    attr_reader :rows, :computed_sends, :string_evals

    def initialize(path, declarations, root)
      @path = path
      @declarations = declarations
      @root = root
      @frames = [[:program]]
      @rows = []
      @computed_sends = 0
      @string_evals = 0
      super()
    end

    def visit_module_node(node) = push([:module, SurfaceWriteCensus.constant_name(node.constant_path)]) { super }
    def visit_class_node(node) = push([:class, SurfaceWriteCensus.constant_name(node.constant_path)]) { super }
    def visit_lambda_node(node) = push([:lambda, node]) { super }

    def visit_singleton_class_node(node)
      note(classify(node.expression), "names(class<<)", :"class<<", node) unless node.expression.is_a?(Prism::SelfNode)
      push([:sclass, node.expression]) { super }
    end

    def visit_def_node(node)
      if node.receiver && !node.receiver.is_a?(Prism::SelfNode)
        note(classify(node.receiver), "names", :"def recv.x", node)
      elsif in_def? && node.receiver.nil?
        # A nested def installs on the default definee when the outer method runs.
        note(self_target, "names", :"nested def", node)
      elsif node.receiver.nil? && rebinding_block?
        note(self_target, "names", :"def in block", node)
      end
      push([:def, node]) { super }
    end

    def visit_call_node(node)
      name = node.name
      args = node.arguments&.arguments || []
      if SEND.include?(name) && !args.empty?
        if SurfaceWriteCensus.literal_name?(args.first)
          inner = args.first.unescaped.to_sym
          if COUNTED.include?(inner)
            handle(node, inner, args.drop(1), via_send: true)
            return visit_parts(node)
          end
        else
          @computed_sends += 1
        end
      end
      @string_evals += 1 if name == :eval && node.receiver.nil? && !args.empty?
      handle(node, name, args) if COUNTED.include?(name)
      visit_parts(node)
    end

    private

    def push(frame)
      @frames.push(frame)
      yield
    ensure
      @frames.pop
    end

    def visit_parts(node)
      node.receiver&.accept(self)
      node.arguments&.accept(self)
      return unless node.block

      if node.block.is_a?(Prism::BlockNode)
        push([:block, node]) { node.block.accept(self) }
      else
        node.block.accept(self)
      end
    end

    def implicit?(receiver) = receiver.nil? || receiver.is_a?(Prism::SelfNode)
    def receiver_target(receiver) = implicit?(receiver) ? self_target : classify(receiver)
    def spelled(verb, via_send) = via_send ? :"#{verb}(send)" : verb

    def handle(node, verb, args, via_send: false)
      if ANCESTRY.include?(verb) then handle_ancestry(node, verb, args, via_send)
      elsif NAMED.include?(verb) then handle_named(node, verb, args, via_send)
      else handle_opener(node, verb, args)
      end
    end

    def handle_ancestry(node, verb, args, via_send)
      return if args.empty? && !node.block.is_a?(Prism::BlockNode) # `include` with no argument is not a mixin

      receiver = node.receiver
      target = receiver_target(receiver)
      if verb == :extend && !implicit?(receiver) && !target.start_with?("exact", "fresh", "alias")
        target = "obj(#{target})"
      end
      note(target, ancestry_payload(args), spelled(verb, via_send), node)
    end

    def handle_named(node, verb, args, via_send)
      return if args.empty?
      return if verb == :attr && node.receiver # `node.attr("x")` in HTML libraries

      literal = if %i[define_method define_singleton_method].include?(verb)
                  SurfaceWriteCensus.literal_name?(args.first)
                else
                  args.all? { |arg| SurfaceWriteCensus.literal_name?(arg) }
                end
      note(receiver_target(node.receiver), literal ? "names" : "TOPNAME", spelled(verb, via_send), node)
    end

    # A block's inner sites carry the target (`&blk` is some block literal's); only a string is a site here.
    def handle_opener(node, verb, args)
      return if node.block || args.empty?

      target = receiver_target(node.receiver)
      if OBJECT_OPENERS.include?(verb) && !target.start_with?("exact", "fresh", "alias", "lexical")
        target = "obj(#{target})"
      end
      note(target, "TOPNAME(string)", verb, node)
    end

    # ---- the target of a write on implicit `self` ----

    def in_def? = @frames.any? { |frame| frame[0] == :def }
    def self_frame_index = @frames.rindex { |frame| SELF_FRAMES.include?(frame[0]) }
    def closure_block?(call) = CLOSURE_CALLS.include?(call.name)

    def rebinding_blocks
      @frames[(self_frame_index + 1)..].select { |frame| frame[0] == :block && !closure_block?(frame[1]) }
    end

    def rebinding_block? = !rebinding_blocks.empty?

    def self_target
      rebinding = rebinding_blocks
      return outside(rebinding.last) { block_self_target(rebinding.last[1]) } unless rebinding.empty?

      index = self_frame_index
      base = @frames[index]
      case base[0]
      when :program then "toplevel(Object/main)"
      when :class, :module then "lexical"
      when :sclass
        base[1].is_a?(Prism::SelfNode) ? "lexical(singleton)" : "sclass(#{outside(base) { classify(base[1]) }})"
      when :def then def_self_target(base[1], index)
      end
    end

    # Runs the block as the walk stood just outside `frame`. The receiver of an opener, the expression of a
    # `class <<` and the receiver of `tap` are evaluated before their block or body is entered, so their own
    # frame must not answer for them: `singleton_class.class_eval { … }` would otherwise ask the block for
    # the `self` its own receiver is derived from, without end.
    def outside(frame)
      saved = @frames
      @frames = @frames[0...@frames.index { |candidate| candidate.equal?(frame) }]
      yield
    ensure
      @frames = saved
    end

    def def_self_target(def_node, index)
      return "sdef(other-recv)" if def_node.receiver && !def_node.receiver.is_a?(Prism::SelfNode)

      outer = @frames[0...index].reverse.find { |frame| %i[class module sclass program block].include?(frame[0]) }
      singleton = def_node.receiver.is_a?(Prism::SelfNode) || outer&.first == :sclass
      case outer&.first
      when :program then "toplevel-def(any self)"
      when :class then singleton ? "self-in-sdef(class+subclasses)" : "self-in-idef(class)"
      when :module then singleton ? "self-in-sdef(module)" : "self-in-idef(module:extenders)"
      when :sclass then "self-in-sdef(class+subclasses)"
      else "self-in-def(block-owner)"
      end
    end

    # `self` inside a block passed to `call`, when the callee may rebind it.
    def block_self_target(call) # rubocop:disable Metrics/CyclomaticComplexity
      receiver = call.receiver
      case call.name
      when :new then return "fresh" if SurfaceWriteCensus.factory_new?(call, FACTORIES)
      when :define
        return "fresh" if SurfaceWriteCensus.constant?(receiver) && SurfaceWriteCensus.constant_name(receiver) == "Data"
      when *OPENERS then return opened_target(call)
      when :included, :prepended then return "hook-block(includers)" if receiver.nil?
      when :class_methods then return "fresh(ClassMethods)" if receiver.nil?
      when :refine then return "refinement"
      when :define_method, :define_singleton_method then return "self-in-defined-method"
      end
      "BLOCKSELF?(#{call.name})"
    end

    def opened_target(call)
      return "lexical" if implicit?(call.receiver)

      inner = classify(call.receiver)
      OBJECT_OPENERS.include?(call.name) && !inner.start_with?("exact", "fresh", "alias") ? "obj(#{inner})" : inner
    end

    # ---- the target of an explicit receiver ----

    def classify(node)
      case node
      when Prism::ConstantReadNode, Prism::ConstantPathNode then classify_constant(node)
      when Prism::SelfNode then self_target
      when Prism::LocalVariableReadNode then classify_local(node.name)
      when Prism::ParenthesesNode
        body = node.body
        body.is_a?(Prism::StatementsNode) && body.body.size == 1 ? classify(body.body.first) : "TOP(expr)"
      when Prism::CallNode then classify_call(node)
      when Prism::InstanceVariableReadNode then "TOP(ivar)"
      when Prism::ItLocalVariableReadNode then "TOP(it)"
      else "TOP(#{SurfaceWriteCensus.node_kind(node)})"
      end
    end

    def classify_constant(node)
      name = SurfaceWriteCensus.constant_name(node)
      if @declarations.aliased?(name) then "alias-const"
      elsif @declarations.declared?(name) then "exact(project)"
      else "exact(external:#{name.split('::').first})"
      end
    end

    def classify_call(node)
      receiver = node.receiver
      case node.name
      when :singleton_class then "singleton_of(#{receiver_target(receiver)})"
      when :class then implicit?(receiver) ? "self.class(class+subclasses)" : "TOP(x.class)"
      when :new then classify_new(node)
      when :const_get, :constantize, :safe_constantize
        arg = node.arguments&.arguments&.first
        SurfaceWriteCensus.literal_name?(arg) || node.name != :const_get ? "TOP(const_get:literal?)" : "TOP(const_get)"
      when :const_set
        SurfaceWriteCensus.factory_new?(node.arguments&.arguments&.[](1)) ? "fresh" : "TOP(const_set)"
      else "TOP(call:#{node.name})"
      end
    end

    def classify_new(node)
      return "fresh" if SurfaceWriteCensus.factory_new?(node)
      if SurfaceWriteCensus.constant?(node.receiver)
        return "obj_new(#{SurfaceWriteCensus.constant_name(node.receiver)})"
      end

      "TOP(call:new)"
    end

    def classify_local(name)
      @frames.reverse_each do |frame|
        found = case frame[0]
                when :def then def_local(frame[1], name)
                when :block then block_local(frame, name)
                when :class, :module, :sclass, :program then local_writes(@root, name)
                when :lambda
                  "TOP(lambda-param)" if SurfaceWriteCensus.required_names(frame[1].parameters).include?(name)
                end
        return found if found
      end
      "TOP(local)"
    end

    def def_local(def_node, name)
      params = def_node.parameters
      if params
        required = params.requireds.select { |param| param.respond_to?(:name) }.map(&:name)
        rest = [params.rest, params.keyword_rest, params.block].compact.select { |param| param.respond_to?(:name) }
        all = required + params.optionals.map(&:name) + params.keywords.map(&:name) + rest.map(&:name)
        if all.include?(name)
          return "hook-param(#{def_node.name})" if MIXIN_HOOKS.include?(def_node.name) && required.first == name
          return "inherited-param(subclasses)" if def_node.name == :inherited && required.first == name

          return "TOP(param)"
        end
      end
      local_writes(def_node, name)
    end

    def block_local(frame, name)
      call = frame[1]
      return nil unless SurfaceWriteCensus.required_names(call.block.parameters).include?(name)

      receiver = call.receiver
      return "fresh" if SurfaceWriteCensus.factory_new?(call, FACTORIES)
      return "hook-block-param" if %i[included prepended].include?(call.name) && receiver.nil?
      if %i[each map each_with_index].include?(call.name) && receiver.is_a?(Prism::ArrayNode) &&
         receiver.elements.all? { |element| SurfaceWriteCensus.constant?(element) }
        return "set(const-array)"
      end
      if %i[tap then].include?(call.name) && receiver
        return "blockparam(tap/then:#{outside(frame) { classify(receiver) }})"
      end

      "TOP(blockparam:#{call.name})"
    end

    WRITE_GATES = [Prism::DefNode, Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode].freeze
    LOCAL_WRITES = [Prism::LocalVariableWriteNode, Prism::LocalVariableTargetNode,
                    Prism::LocalVariableOperatorWriteNode, Prism::LocalVariableOrWriteNode,
                    Prism::LocalVariableAndWriteNode, Prism::RequiredParameterNode,
                    Prism::OptionalParameterNode].freeze

    # The flow-insensitive write set of a local in a scope. One write that is not a plain assignment of a
    # classifiable value makes the local `top`.
    def local_writes(scope, name)
      writes = []
      collect_writes(scope, name, writes, true)
      return "TOP(local:no-write)" if writes.empty?

      kinds = writes.map { |write| written_kind(write) }.uniq
      kinds.size == 1 ? kinds.first : (kinds.find { |kind| kind.start_with?("TOP") } || "set(mixed)")
    end

    def written_kind(write)
      return "TOP(local:opaque-write)" unless write.is_a?(Prism::LocalVariableWriteNode)

      value = write.value
      if SurfaceWriteCensus.constant?(value) then "set(const-local)"
      elsif SurfaceWriteCensus.factory_new?(value) then "fresh"
      elsif value.is_a?(Prism::CallNode) && value.name == :new && SurfaceWriteCensus.constant?(value.receiver)
        "obj_new(#{SurfaceWriteCensus.constant_name(value.receiver)})"
      elsif value.is_a?(Prism::CallNode) && value.name == :const_set then classify_call(value)
      elsif value.is_a?(Prism::SelfNode) then "self-alias"
      else "TOP(local:#{SurfaceWriteCensus.node_kind(value)}#{":#{value.name}" if value.is_a?(Prism::CallNode)})"
      end
    end

    def collect_writes(node, name, out, top)
      return if node.nil?
      return if !top && WRITE_GATES.any? { |gate| node.is_a?(gate) }

      out << node if LOCAL_WRITES.any? { |kind| node.is_a?(kind) } && node.name == name
      node.compact_child_nodes.each { |child| collect_writes(child, name, out, false) }
    end

    # ---- the payload of a mixin ----

    def ancestry_payload(args)
      return "TOPMOD(none)" if args.empty?

      kinds = args.map { |arg| module_kind(arg) }
      kinds.find { |kind| kind.start_with?("TOPMOD") } || kinds.find { |kind| kind.include?("HOOKED") } ||
        kinds.find { |kind| kind.include?("external") } || kinds.first
    end

    def module_kind(arg)
      if SurfaceWriteCensus.constant?(arg) then constant_module_kind(SurfaceWriteCensus.constant_name(arg))
      elsif arg.is_a?(Prism::SelfNode) then "mod(self)"
      elsif SurfaceWriteCensus.factory_new?(arg, %w[Module]) then "mod(fresh-inline)"
      elsif arg.is_a?(Prism::SplatNode) then "TOPMOD(splat)"
      else "TOPMOD(#{SurfaceWriteCensus.node_kind(arg)}#{":#{arg.name}" if arg.is_a?(Prism::CallNode)})"
      end
    end

    def constant_module_kind(name)
      hooked = @declarations.either_suffix(@declarations.hooked, name).reject { |_, marks| marks.empty? }
      if !hooked.empty? then "mod(project,HOOKED)"
      elsif !@declarations.either_suffix(@declarations.modules, name).empty? then "mod(project,plain)"
      else "mod(external)"
      end
    end

    # ---- the names a site spells ----

    def names_of(verb, node)
      case node
      when Prism::DefNode then [node.name.to_s]
      when Prism::SingletonClassNode
        (node.body&.child_nodes || []).compact.grep(Prism::DefNode).map { |child| child.name.to_s }
      when Prism::CallNode then call_names(verb.to_s, node)
      else []
      end
    end

    def call_names(verb, node)
      args = node.arguments&.arguments || []
      args = args.drop(1) if SEND.include?(node.name)
      return mixed_in_names(args) if verb.start_with?("include", "prepend", "extend")

      names = args.select { |arg| SurfaceWriteCensus.literal_name?(arg) }.map(&:unescaped)
      names = names.first(1) if verb.start_with?("define_method", "define_singleton_method")
      names = names.flat_map { |name| [name, "#{name}="] } if verb.start_with?("attr_accessor", "attr_writer")
      names
    end

    def mixed_in_names(args)
      args.flat_map do |arg|
        next [] unless SurfaceWriteCensus.constant?(arg)

        name = SurfaceWriteCensus.constant_name(arg)
        @declarations.either_suffix(@declarations.module_names, name).values.flatten
      end
    end

    def note(target, payload, verb, node)
      @rows << Row.new(target, payload, verb, @path, node.location.start_line,
                       node.slice.lines.first.strip[0, 110], names_of(verb, node).uniq)
    end
  end

  module_function

  # The census of `{ path => source }`. A source Prism cannot parse into a tree is left out.
  def of_sources(sources)
    parsed = sources.map { |path, source| [path, Prism.parse(source).value] }
    declarations = Declarations.new
    parsed.each { |_, tree| tree.accept(declarations) }
    census = Census.new(parsed.size, [], 0, 0, declarations.hook_call_sites.size,
                        declarations.hooked.count { |_, marks| !marks.empty? }, declarations.modules.size,
                        declarations.classes.size)
    parsed.each { |path, tree| add_file(census, path, tree, declarations) }
    census
  end

  def add_file(census, path, tree, declarations)
    sites = Sites.new(path, declarations, tree)
    tree.accept(sites)
    census.rows.concat(sites.rows)
    census.computed_sends += sites.computed_sends
    census.string_evals += sites.string_evals
  end

  # The census of a checkout: its tracked Ruby files outside test, vendored and sample directories.
  def of_project(dir)
    files = Dir.chdir(dir) { `git ls-files '*.rb'`.lines.map(&:chomp) }.grep_v(TEST_PATHS)
    sources = files.filter_map do |file|
      path = File.join(dir, file)
      [file, File.read(path)] if File.file?(path)
    end
    census = of_sources(sources.to_h)
    census.files = files.size
    census
  end

  def render(name, census, rows: false)
    cells = census.cells
    lines = ["## #{name}: files=#{census.files} classes=#{census.classes} modules=#{census.modules} " \
             "hooked_modules=#{census.hooked_modules} sites=#{census.rows.size} " \
             "computed_send=#{census.computed_sends} eval=#{census.string_evals} " \
             "explicit_hook_calls=#{census.hook_calls}"]
    TARGET_CLASSES.each do |target|
      counts = PAYLOAD_CLASSES.map { |payload| "#{payload}=#{cells[[target, payload]] || 0}" }.join(" ")
      lines << "   #{target.ljust(10)} #{counts}"
    end
    lines << "   top by kind: #{census.top_kinds.map { |kind, count| "#{kind}=#{count}" }.join(' ')}"
    lines << "   top x every after the argument-kind exclusion: #{census.unbounded_rows.size}"
    lines.concat(top_lines(census)) if rows
    lines.join("\n")
  end

  def top_lines(census)
    census.top_rows.sort_by { |row| [row.payload_class, row.target] }.map do |row|
      "     [#{row.kind}/#{row.payload_class}] #{row.target} | #{row.payload} | #{row.verb} | " \
        "#{row.path}:#{row.line} | #{row.snippet}"
    end
  end

  def totals(censuses)
    rows = censuses.flat_map(&:rows)
    by_target = rows.group_by(&:target_class).transform_values(&:size)
    shares = TARGET_CLASSES.map do |target|
      count = by_target[target] || 0
      "#{target}=#{count} (#{rows.empty? ? 0.0 : (100.0 * count / rows.size).round(1)}%)"
    end
    unbounded = censuses.map { |census| census.unbounded_rows.size }
    "## total: projects=#{censuses.size} sites=#{rows.size} #{shares.join(' ')} " \
      "explicit_hook_calls=#{censuses.sum(&:hook_calls)} " \
      "top x every after the argument-kind exclusion: #{unbounded.sum} in #{unbounded.count(&:positive?)} projects"
  end

  def run(argv, out: $stdout)
    argv = argv.dup
    rows = !argv.delete("--rows").nil?
    json = (at = argv.index("--json")) ? argv.slice!(at, 2).last : nil
    abort "usage: surface_write_census.rb [--rows] [--json FILE] PROJECT_DIR..." if argv.empty?

    censuses = argv.to_h { |dir| [File.basename(File.expand_path(dir)), of_project(dir)] }
    censuses.each { |name, census| out.puts render(name, census, rows: rows) }
    out.puts totals(censuses.values) if censuses.size > 1
    File.write(json, JSON.generate(censuses.transform_values(&:to_h))) if json
  end
end

SurfaceWriteCensus.run(ARGV) if $PROGRAM_NAME == __FILE__
