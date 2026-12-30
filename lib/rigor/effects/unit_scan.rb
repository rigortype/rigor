# frozen_string_literal: true

require "prism"

require_relative "../source/constant_path"
require_relative "../source/node_children"
require_relative "attribution"
require_relative "callee_rule"
require_relative "catalog"
require_relative "defined_operand"
require_relative "definition_context"
require_relative "envelope_index"
require_relative "file_collection"
require_relative "label_set"
require_relative "mutation_classifier"
require_relative "narrowing"
require_relative "origin"
require_relative "plugin_facts"
require_relative "summary"

module Rigor
  module Effects
    # Scans one **effect unit** — a method body — into its direct {Summary} plus the unresolved edges the
    # propagator later closes over (ADR-103 WD4).
    #
    # Two rules shape the walk:
    #
    # - **Containment.** A block literal's origins always join the enclosing method's summary, whether the
    #   callee invokes the block now, later, or never; an envelope is a contract about the method's *code*.
    #   So the walk simply descends into `BlockNode`s and stops only at a nested `def` or at a
    #   `define_method` with a literal name, both of which are units of their own.
    # - **Observation.** Everything the walk knows about a receiver comes from what the typer already
    #   decided at that call node ({Collector::CallRecord}); the scan resolves nothing, walks no callee,
    #   and touches no `Scope`.
    #
    # What it cannot prove it taints, and a taint is never a finding — the summary reads "these effects,
    # and possibly more".
    # Long by construction: the walk carries one `when` per Ruby construct that originates an effect, and
    # splitting that table across classes would put the vocabulary in one file and the reasons in another.
    class UnitScan # rubocop:disable Metrics/ClassLength
      # `$~` and `$_` are frame-local, not global state (#1363): Ruby keeps them in the special-variable slot
      # of the body that runs them. The blocks that body creates reach the same slot, except the root block
      # of a `Thread.new`, `Fiber.new` or `Ractor.new`, which has its own; a call into a method defined with
      # `def` does not reach it. A read of one is not `reads-global`, and a write (`$_ = line`, `$~ = nil`)
      # binds only that slot, so it earns no label, as a local-variable write earns none — except in a
      # `define_method` body (`@shared_slot`), which runs on the slot of the body that defined it and so
      # shares it with every sibling defined there. The rest of the match family (`$&`, `` $` ``, `$'`, `$+`,
      # `$1`…) are Prism nodes of their own that this scan does not colour, and none can be assigned.
      FRAME_LOCAL_GLOBALS = %i[$~ $_].to_set.freeze

      # `$!` and `$@` are the exception being rescued and its backtrace. They are not frame-local: a read
      # reaches the dynamically enclosing rescue clause, whichever frame runs it — a caller's, or a callee's
      # that yields to a block written here. So `$!` is an implicit argument of the running call rather than
      # program state, and a read of it is not `reads-global`. A read of `$@` reads that exception's backtrace
      # as `e.backtrace` would, and a read of an object's state is never labelled. A write is another matter
      # and stays `gvar-write`: `$@ = bt` changes that object, which the rescuing frame observes
      # (`rescue => e` sees the new backtrace). Ruby refuses `$! = x`.
      RESCUED_EXCEPTION_GLOBALS = %i[$! $@].to_set.freeze

      # The globals whose read is not `reads-global`.
      UNCOLOURED_READS = (FRAME_LOCAL_GLOBALS | RESCUED_EXCEPTION_GLOBALS).freeze

      REFLECTIVE_SEND = %i[send public_send __send__].to_set.freeze

      # The constructs under which a call may not run (#1048). Only the `responds:` bit reads this, and
      # only to refuse to record a response the body might not perform: `render :edit if x` leaves the
      # other path taking Rails' implicit render.
      #
      # The modifier forms need no entry of their own — Prism spells `render :x if y` as an ordinary
      # `IfNode` — and `RescueNode` is the rescue CLAUSE rather than the body it guards, so a `render` in
      # the `begin` half of `begin … rescue … end` is at depth zero, which is right: that half runs.
      #
      # A `LambdaNode` is here for the same reason and needs no exemption: `@after = -> { redirect_to
      # "/" }` stores a response rather than performing one, and the body may never be called at all.
      #
      # A **block** is branching too, but is answered by {#branching?} rather than listed here, because
      # only the CALL that owns it can say whether it is one. `User.transaction { redirect_to "/" }`,
      # `[1].each { redirect_to "/" }` and `x.presence&.then { … }` all contain a call the body may not
      # make, and recording a response from one would drop the implicit-render edge AND leave the unit
      # reading exhaustive — the combination this bit exists to prevent.
      BRANCHING = [
        Prism::IfNode, Prism::UnlessNode, Prism::CaseNode, Prism::CaseMatchNode,
        Prism::WhileNode, Prism::UntilNode, Prism::ForNode,
        Prism::RescueNode, Prism::RescueModifierNode, Prism::AndNode, Prism::OrNode,
        Prism::LambdaNode
      ].to_set.freeze

      # The one block a response may be recorded through: `respond_to`'s own. It is the format dispatcher
      # rather than a conditional, and it always runs — but its ARMS do not, so `f.html { … }` is an
      # ordinary branching block and a `render json:` in the `f.json` arm no longer stands the `f.html`
      # arm's implicit render down (#1048). The dispatcher's other half is the per-arm conventional edge
      # (#1071): each `format.<fmt>` arm the body spells renders `<action>.<fmt>` where the arm's block
      # does not answer on every path of its own body, exactly as an uninstrumented action renders
      # `<action>.html`. The arms are read off the same syntax that marks the block transparent.
      DISPATCH_SELECTORS = %i[respond_to respond_with].to_set.freeze

      # Selectors a per-class POSTURE default must never answer for, because a more specific reading of
      # the same site exists and would be swallowed: `send` and friends are the `dynamic-send` taint, and
      # `call` is the `opaque-callable` one. An explicit ROW still wins (`Fiddle::Function#call` is
      # `ffi`) — it is only the class default that steps aside.
      DEFERRED_SELECTORS = %i[send public_send __send__ call].to_set.freeze

      # `eval` and its family with a *string* argument, and `binding`, hand the analyzer code it cannot
      # read. The design note § 5.1 puts them outside the catalogue for exactly that reason: there is no
      # upper bound to give, only the honest "and possibly more". The BLOCK forms
      # (`instance_eval { … }`) are containment and must not taint, so the taint is conditioned on a
      # positional argument being present.
      EVAL_SELECTORS = %i[eval instance_eval class_eval module_eval].to_set.freeze

      # The construct origins this scan can produce, spelled once. A construct origin is line-free and
      # carries no per-site state, so every site that produces one produces the SAME value — allocating a
      # fresh `Data` per `@ivar` write in a project's every method was pure garbage.
      DEFINE_METHOD = Origin.construct("define-method")
      XSTRING = Origin.construct("xstring")
      GVAR_READ = Origin.construct("gvar-read")
      GVAR_WRITE = Origin.construct("gvar-write")
      CVAR_READ = Origin.construct("cvar-read")
      CVAR_WRITE = Origin.construct("cvar-write")
      IVAR_WRITE = Origin.construct("ivar-write")
      ALIAS = Origin.construct("alias")
      UNDEF = Origin.construct("undef")
      RECEIVER_MUTATION = Origin.construct("receiver-mutation")
      private_constant :DEFINE_METHOD, :XSTRING, :GVAR_READ, :GVAR_WRITE, :CVAR_READ, :CVAR_WRITE,
                       :IVAR_WRITE, :ALIAS, :UNDEF, :RECEIVER_MUTATION

      # What a receiver rooted at implicit self spells as the head of a receiver path. Must agree with
      # `Rigor::Plugin::EffectAttribution::SELF_HEAD`, which is what a plugin writes; spelled again rather
      # than required so the effects namespace does not pull the plugin contract in, and pinned by spec.
      SELF_PATH_HEAD = "self"

      GLOBAL_READ = LabelSet.new(["reads-global"])
      GLOBAL_WRITE = LabelSet.new(["writes-global"])
      MUTATE_STATIC = LabelSet.new(["writes-global"])
      MUTATE_SELF = LabelSet.new(["writes-this"])
      IO_PROCESS = LabelSet.new(["io.process"])

      # `define_method(:literal) { … }` — the block becomes `literal`'s body (WD14), so the call is a unit
      # declaration wherever it appears: in a class body it is the only way that method exists, and inside
      # another method it is a definition the enclosing method performs (`writes-global`) rather than code
      # the enclosing method contains. A non-literal name has no key to file the block under, so it stays
      # contained in the enclosing method and this returns nil. Which side the method lands on is the
      # {DefinitionContext}'s to say.
      #
      # @return `[name, body, parameters]`
      def self.define_method_unit(node)
        return nil unless node.name == :define_method && node.receiver.nil?

        first = node.arguments&.arguments&.first
        return nil unless first.is_a?(Prism::SymbolNode) && first.unescaped

        block = node.block
        return nil unless block.is_a?(Prism::BlockNode)

        [first.unescaped, block.body, block.parameters]
      end

      # @param context — the {DefinitionContext} the body runs under. Its singleton bit — whether the
      #   unit's `self` is a class object (`def self.x`, a `def` in `class << self`) — is the axis that
      #   separates `writes-this` from `writes-global` on an ivar write; the rest says where the units
      #   nested in the body land
      # @param block_parameter — the unit's `&blk` parameter name, if any; a call on it is
      #   forwarding, not an opaque callable
      # @param calls — node-identity table of {Collector::CallRecord}s
      # @param attribution — the project's `effects.attribution:` table
      # @param envelopes — the envelopes a call site may import as a `≤` bound (#386)
      # @param plugin_facts — the loaded plugins' `effect_attributions:` (#387)
      # @param owner_class — the class this unit is defined on — the carrier an
      #   implicit-self call's envelope is looked up under, since the syntax spells `Kernel#name`
      # @param method_name — this unit's own selector — what a `super` in its body names as
      #   the target the propagator resolves above `owner_class` (#446). With no name to state, a `super`
      #   taints instead.
      # @param non_public — whether the class body declared this unit `private` or `protected`
      #   (#1048). Only a UNIT callee rule reads it, and only to decline: Rails' `action_methods` is a
      #   controller's PUBLIC instance methods, so a private helper is never implicitly rendered — while
      #   a project that happens to ship a template of the same name would otherwise hand that
      #   template's effects to the helper.
      # @param shared_slot — whether the body is a `define_method` block, which runs on the special-variable
      #   slot of the body that defined it rather than on one of its own (#1363). A write to a
      #   {FRAME_LOCAL_GLOBALS} name there reaches every sibling defined in that body, so it stays
      #   `writes-global`.
      def initialize(context:, parameters:, block_parameter:, owned_locals:, calls:, # rubocop:disable Metrics/ParameterLists
                     attribution: Attribution.empty, envelopes: EnvelopeIndex.empty,
                     plugin_facts: PluginFacts.empty, owner_class: nil, method_name: nil,
                     non_public: false, shared_slot: false, private_reads: Set.new)
        singleton = context.singleton?
        @singleton = singleton
        # The context at the walk's current position. It starts as the body's own and moves only inside a
        # block or `class << self` body that rebinds `self`; the unit's singleton bit does not move with it.
        @context = context
        @block_parameter = block_parameter
        @calls = calls
        @attribution = attribution
        @envelopes = envelopes
        @plugin_facts = plugin_facts
        @owner_class = owner_class
        @method_name = method_name
        @non_public = non_public ? true : false
        @shared_slot = shared_slot ? true : false
        @mutation = MutationClassifier.new(
          singleton: singleton, parameters: parameters, owned_locals: owned_locals, private_reads: private_reads
        )
        @bundles = {}
        @declared_bundles = {}
        @causes = []
        @edges = []
        @nested = []
        @delegates_upward = false
        # #1048 — whether a plugin row marked `responds:` fired **unconditionally** in this unit, i.e.
        # the body supplied the framework's answer on every path through it. It is what stands a UNIT
        # callee rule down: an action that called `render :edit` or `redirect_to` outright did not take
        # Rails' implicit render.
        #
        # Conditional does not count, and that is the whole of the bit's care. `redirect_to root_path if
        # @user.nil?` leaves the other path taking the implicit render, so a unit that recorded the
        # response there would drop the template edge AND read exhaustive — the one combination an
        # effect summary may never produce. {@conditional} counts the branching ancestors the walk is
        # inside; only a depth of zero answers.
        @responded = false
        @conditional = 0
        @transparent_blocks = Set.new.compare_by_identity
        # #1071 — a `respond_to` dispatcher's format arms, read for the per-arm conventional edge that
        # replaced the single `html` unit edge. Each arm is one `format.<fmt>` call made on the
        # dispatcher's block parameter, and an arm's own block is a branch the scan walks with the same
        # {@conditional} bit scoped to it: a `responds:` row fired at the arm's top level stands THAT
        # arm's conventional template down, exactly as a unit-level response stands the implicit render
        # down. `@arms_by_block` maps an arm block node to its arm so the walk can open the scope;
        # `@arm_stack` holds the open ones with the depth their body's top level sits at;
        # `@block_stack` is every open block node, so an arm call is recognised by its enclosing block
        # being one of {@transparent_blocks}; `@dispatch_top_level` remembers whether a dispatcher was
        # spelled at the unit's top level, which is what lets the unit rule stand down for the standard
        # responder while an action whose `respond_to` is inside a branch still keeps its plain implicit
        # render.
        @format_arms = []
        @arms_by_block = {}.compare_by_identity
        @arm_stack = []
        @block_stack = []
        @dispatch_top_level = false
        # #391 — set only where a site could not carry the bit on an edge; see {#record_edge}.
        @unclaimed = false
      end

      # Units discovered inside this one — a nested `def`, or a `define_method` with a literal name whose
      # block becomes that method's body. Each is `[name, body context, body_node, parameters_node,
      # shared_slot]`, the context being the {DefinitionContext}'s answer at the definition and `shared_slot`
      # true for the `define_method` block (see {#initialize}). One it cannot place is omitted.
      attr_reader :nested

      # Whether this body reaches `super` — an override that delegates upward still runs whatever the
      # superclass does. Nested `def`s are unit boundaries, so a `super` counted here is this unit's.
      #
      # A separate reading of the same node from the edge {#visit_super} records: what this bit answers is
      # whether a framework's claim about the selector survives the class having written a body for it
      # ({FrameworkUnits.replaced?}, #440), which is a question about the *class*, not about what the
      # parent implementation does.
      def delegates_upward?
        @delegates_upward
      end

      # Walks `body` and returns `[Summary, edges]`.
      def run(body)
        @memo = MemoShape::Lazy.new(body) # ADR-103 WD20 — which ivar writes are memoizing, walked on first ask
        @uncalled = nil # the calls in a `defined?` operand that Ruby does not run ({DefinedOperand})
        walk(body)
        apply_unit_callees
        summary = Summary.new(
          bundles: @bundles, declared_bundles: @declared_bundles,
          exhaustive: @causes.empty?, causes: @causes, unclaimed: @unclaimed
        )
        [summary, @edges]
      end

      # One `format.<fmt>` arm of a `respond_to` dispatcher (#1071): the format it spells, and whether a
      # plugin `responds:` row fired unconditionally in the arm's own block. `responded` is mutated by the
      # walk (a Struct, unlike the Data rows the rules produce) and `conventional?` is the any/all
      # exclusion — those two arms serve every format and can name no single template.
      FormatArm = Struct.new(:format, :responded, keyword_init: true) do
        def conventional? = format != "any" && format != "all"
      end

      private

      def add(origin, labels)
        return if labels.empty?

        @bundles[origin] = @bundles.key?(origin) ? @bundles[origin].join(labels) : labels
      end

      def add_declared(origin, labels)
        return if labels.empty?

        @declared_bundles[origin] = @declared_bundles.key?(origin) ? @declared_bundles[origin].join(labels) : labels
      end

      def taint(cause, detail = nil)
        @causes << [cause, detail]
      end

      def walk(node)
        return unless node.is_a?(Prism::Node)
        return if unit_boundary?(node)

        visit(node)
        return walk_children(node) unless branching?(node)

        @conditional += 1
        arm = enter_arm_block(node)
        walk_children(node)
        @arm_stack.pop if arm
        @conditional -= 1
      end

      # The children, with the block stack maintained: an arm call is recognised by its innermost
      # enclosing block being one of the dispatcher's transparent ones, so every `BlockNode` the walk
      # descends into has to be on the stack while its body runs (#1071).
      def walk_children(node)
        if node.is_a?(Prism::BlockNode)
          @block_stack.push(node)
          node.rigor_each_child { |child| walk(child) }
          @block_stack.pop
        elsif DefinitionContext.rebinds?(node)
          walk_rebinding(node)
        else
          node.rigor_each_child { |child| walk(child) }
        end
      end

      # The children of a node one of which may run under another {DefinitionContext} — a `class_eval`
      # block, a `class << self` body — so a unit nested there is keyed where Ruby defines it.
      def walk_rebinding(node)
        outer = @context
        node.rigor_each_child do |child|
          @context = outer.for_child(node, child)
          walk(child)
        end
        @context = outer
      end

      # Whether the walk is entering a construct whose body may not run. A `BlockNode` answers from the
      # call that owns it, which {#visit_call} has already marked — `walk` visits a node before its
      # children, so the mark is always in place by the time the block is reached.
      def branching?(node)
        return !@transparent_blocks.include?(node) if node.is_a?(Prism::BlockNode)

        BRANCHING.include?(node.class)
      end

      # A nested unit is recorded and NOT descended into: its body belongs to its own summary, and the
      # enclosing method gets only the `writes-global` of having defined it. One the {DefinitionContext}
      # cannot place is not descended into either, and belongs to no summary.
      def unit_boundary?(node)
        case node
        when Prism::DefNode
          context = @context.def_body(node)
          @nested << [node.name.to_s, context, node.body, node.parameters, false] if context
          true
        when Prism::CallNode
          declared = self.class.define_method_unit(node)
          return false unless declared

          name, body, parameters = declared
          context = @context.module_call_body
          @nested << [name, context, body, parameters, true] if context
          add(DEFINE_METHOD, MUTATE_STATIC)
          true
        else
          false
        end
      end

      def visit(node) # rubocop:disable Metrics/CyclomaticComplexity
        case node
        when Prism::CallNode then visit_call(node)
        when Prism::XStringNode, Prism::InterpolatedXStringNode
          add(XSTRING, IO_PROCESS)
        when Prism::GlobalVariableReadNode
          add(GVAR_READ, GLOBAL_READ) unless UNCOLOURED_READS.include?(node.name)
        when Prism::GlobalVariableWriteNode, Prism::GlobalVariableOperatorWriteNode,
             Prism::GlobalVariableOrWriteNode, Prism::GlobalVariableAndWriteNode,
             Prism::GlobalVariableTargetNode
          # A target is a multiple assignment's, a `for` loop's or a `rescue =>` clause's.
          add(GVAR_WRITE, GLOBAL_WRITE) unless !@shared_slot && FRAME_LOCAL_GLOBALS.include?(node.name)
        when Prism::ClassVariableReadNode
          add(CVAR_READ, GLOBAL_READ)
        when Prism::ClassVariableWriteNode, Prism::ClassVariableOperatorWriteNode,
             Prism::ClassVariableOrWriteNode, Prism::ClassVariableAndWriteNode
          add(CVAR_WRITE, MUTATE_STATIC)
        when Prism::InstanceVariableWriteNode, Prism::InstanceVariableOperatorWriteNode,
             Prism::InstanceVariableOrWriteNode, Prism::InstanceVariableAndWriteNode
          add(IVAR_WRITE, @singleton ? MUTATE_STATIC : @memo.label(node, MUTATE_SELF))
        when Prism::AliasMethodNode, Prism::AliasGlobalVariableNode
          add(ALIAS, MUTATE_STATIC)
        when Prism::UndefNode
          add(UNDEF, MUTATE_STATIC)
        when Prism::IndexOperatorWriteNode, Prism::IndexOrWriteNode, Prism::IndexAndWriteNode,
             Prism::CallOperatorWriteNode, Prism::CallOrWriteNode, Prism::CallAndWriteNode
          classify_mutation(node.receiver)
        when Prism::SuperNode, Prism::ForwardingSuperNode
          visit_super
        when Prism::DefinedNode
          DefinedOperand.collect_uncalled(node.value, @uncalled ||= Set.new.compare_by_identity)
        end
      end

      # `super` in every shape — bare, `super()`, `super(args)`, and each of those inside a block or a
      # rescue, since the walk descends into both (#446).
      #
      # It is a dispatch and must contribute like one. What the scan can settle from the syntax is the
      # *identity* of the target — this unit's own class and selector — and nothing more: which definition
      # sits above the class is a question about the whole project, so it goes out as an edge and the
      # propagator resolves it against the merged ancestry, tainting when nothing there answers.
      #
      # A unit with no class or no name has no target to state. That is not a shape the scanner produces,
      # and the taint is what a "cannot say" must read as rather than a silently dropped call.
      def visit_super
        @delegates_upward = true
        return taint("unresolved-super", @method_name) if @owner_class.nil? || @method_name.nil?

        @edges << FileCollection::Edge.new(
          receiver_class: @owner_class, kind: @singleton ? :singleton : :instance,
          selector: @method_name, self_call: true, super_call: true
        )
      end

      def visit_call(node)
        mark_transparent_block(node)
        record_format_arm(node)
        record = @calls[node]
        attribute(node, record)
        plugin = attribute_plugin(node, record)
        envelope = import_envelope(node, record)
        # A DISCHARGING plugin row bounds the site exactly as an imported envelope does (ADR-103 WD6): a
        # first-party bundled plugin's framework-derived attribution is a trusted claim about a callee the
        # analyzer will never read, so "the receiver was Dynamic" and "no project definition answered" are
        # both already accounted for. `Rails.env` on an app with no Rails RBS is the measured case — the
        # row says what it does, and a `dynamic-receiver` taint beside it would be noise that never clears.
        bound = envelope || (plugin&.discharge? ? plugin : nil)
        visit_uncatalogued(node, record, bound) unless claimed_by_catalogue?(node, record)
        visit_block_argument(node)
      end

      # `respond_to do |format| … end` — the block that is a dispatcher rather than a branch. Marked by
      # identity, because a `BlockNode` cannot name the call it belongs to and two structurally equal
      # blocks in one body are two blocks (#1048). A dispatcher spelled at the unit's top level is also
      # remembered (#1071): its arms answer for the whole body, so the conventional `<action>.html` unit
      # edge stands down; a dispatcher inside a branch does not cover the fall-through path.
      def mark_transparent_block(node)
        return unless node.receiver.nil? && DISPATCH_SELECTORS.include?(node.name)

        block = node.block
        @transparent_blocks << block if block.is_a?(Prism::BlockNode)
        @dispatch_top_level ||= true if @conditional.zero?
      end

      # #1071 — one `format.<fmt>` arm of the enclosing `respond_to`, when the formatter is the block's
      # own parameter: the edge its arm answers for is the conventional `<action>.<fmt>` template, and the
      # walk needs the arm registered and its block (if any) mapped before it descends into that block's
      # body. A call made on anything else in the block is not an arm; a formatter nobody assigned a
      # parameter is a dispatcher whose arms cannot be read, and the unit rule simply keeps its old
      # single answer.
      def record_format_arm(node)
        enclosing = @block_stack.last
        return unless enclosing.is_a?(Prism::BlockNode) && @transparent_blocks.include?(enclosing)

        parameter = block_parameter(enclosing)
        return if parameter.nil?
        return unless node.receiver.is_a?(Prism::LocalVariableReadNode) && node.receiver.name.to_s == parameter

        arm = FormatArm.new(format: node.name.to_s)
        @format_arms << arm
        block = node.block
        @arms_by_block[block] = arm if block.is_a?(Prism::BlockNode)
      end

      # The name of a dispatcher block's first required parameter — `|format|` in the ordinary shape. A
      # `respond_to` whose block spells no parameter (or a splat, or a destructure) has no formatter the
      # walk can name arms on.
      def block_parameter(block)
        params = block.parameters
        return nil unless params.is_a?(Prism::BlockParametersNode)

        required = params.parameters&.requireds
        return nil if required.nil? || required.empty?

        first = required.first
        first.name.to_s if first.respond_to?(:name)
      end

      # Opens an arm scope for the walk: the arm's own block is a branch like any other, and its body's
      # top level sits at the current {@conditional} depth — the value a `responds:` row must fire at for
      # the ARM to count as answered outright.
      def enter_arm_block(node)
        arm = @arms_by_block[node]
        return nil unless arm

        @arm_stack << [arm, @conditional]
        arm
      end

      # The **plugin stratum** (#387; ADR-103 WD6 / WD10): what the plugin that models a framework says
      # this call does.
      #
      # It runs beside the catalogue and beside the project's own `effects.attribution:`, for the reason
      # both of those do: three different authorities can each have something true to say about one call,
      # and a summary that reported only the nearest would be less honest, not simpler. What separates it
      # from {#attribute} is the *taint*: a first-party bundled plugin's row is a discharging stratum, so
      # the site stays exhaustive; a third-party plugin's is a claim and taints exactly like the project's
      # own table.
      #
      # Three receiver shapes, tried nearest-syntax first — a written receiver path (`Rails.cache.read`),
      # a receiver rooted at implicit self inside a framework class (`session[:x] = 1`), and the receiver's
      # class through the project's inheritance chain (`user.save`).
      # @return the row that claimed this call, for {#visit_call} to read as a bound
      def attribute_plugin(node, record)
        return nil unless @plugin_facts.attributions?

        row = plugin_row(node, record)
        return nil if row.nil?

        @responded = true if row.responds && @conditional.zero?
        mark_arm_responded(row)
        edged = callee_edge_taken?(node, row)
        labels = row.narrow ? Narrowing.apply(row.narrow, node) : row.labels
        # A `narrow:` that narrowed to nothing says the call does nothing, and a call that does nothing
        # taints nothing. A row that declares no labels at all is a different statement — since #1048 a
        # row may contribute an EDGE and no label — so it falls through to the taints rather than
        # returning here.
        return row if row.narrow && (labels.nil? || labels.empty?)

        add_declared(Origin.plugin(row.key), labels) unless labels.nil? || labels.empty?
        record_plugin_taints(row, edged)
        row
      end

      # The `responds:` bit scoped to an OPEN format arm (#1071): a row fired at the arm's body top
      # level, so the arm never falls through to its conventional `<action>.<fmt>` template. A deeper
      # response does not stand the arm's own fall-through down, exactly as a conditional response does
      # not stand a unit's implicit render down.
      def mark_arm_responded(row)
        return unless row.responds

        arm, depth = @arm_stack.last
        return if arm.nil?

        arm.responded = true if @conditional == depth
      end

      # A row may discharge AND still taint: `render` states exactly what the CONTROLLER does and says
      # nothing about the template. Where a {CalleeRule} named the template the taint rides the EDGE
      # instead (#1048), so a render that reaches a real unit clears it and one that reaches nothing
      # keeps it — decided by the propagator, which is the only thing that knows.
      def record_plugin_taints(row, edged)
        taint(row.taint, row.key) if row.taint && !edged
        taint("plugin-attribution", row.key) unless row.discharge?
      end

      # #1048 — the call-graph edge a framework method IS, when the plugin's row named a {CalleeRule}.
      # `render :show` inside `UsersController` runs `view:users/show.html`, which is a unit in the same
      # table; the rule reads the call's argument literals and nothing else, and answers nil for anything
      # it cannot settle — a computed target, an unmodelled option, a receiver whose class names no view
      # directory. Nil leaves the site exactly as it was, taint included.
      #
      # @return whether an edge took the row's taint with it
      def callee_edge_taken?(node, row)
        return false if row.callee.nil? || !CalleeRule.site_rule?(row.callee)

        callee = CalleeRule.site(row.callee, node, owner_class: @owner_class, unit_key: @method_name,
                                                   fallbacks: row.callee_fallbacks)
        return false if callee.nil?

        @edges << FileCollection::Edge.new(
          receiver_class: callee.receiver, kind: :singleton, selector: callee.selector, self_call: false,
          taint_if_unresolved: row.taint ? [row.taint, row.key].freeze : nil,
          fallback_selectors: callee.fallbacks
        )
        !row.taint.nil?
      end

      # The UNIT callee rules (#1048): an edge a plugin declares for a body that made no call at all.
      # Rails' implicit render is the whole of the case — an action that falls off its end renders
      # `<controller>/<action>` — so the producing fact is the ABSENCE of a `responds:` row, which only a
      # finished unit scan can observe.
      #
      # Contributes an edge and nothing else — no label, no taint — which is what keeps it from being
      # wrong about a method that is not an action at all.
      #
      # Two units it never applies to, and both are the same false positive twice: a `private` /
      # `protected` member (Rails' `action_methods` is public only) and a `def` nested inside another
      # method. A project with `app/views/users/card.html.erb` and a `private def card` would otherwise
      # hand that template's `io.db.write` to the helper.
      #
      # #1071 widens the answer per `respond_to` arm: a unit that spelled a dispatcher renders one
      # conventional `<action>.<fmt>` template per arm rather than one `<action>.html`, so the row is
      # applied once per arm the walk read, each answered outright (a `responds:` row at the arm's own
      # top level) or degenerate (`any` / `all`) standing its arm's edge down. The `<action>.html` answer
      # is kept where no arm was read, and beside the arms when the dispatcher is nested under a branch,
      # because the plain fall-through still exists on the path that skips it.
      def apply_unit_callees
        return if @responded || @singleton || @non_public
        return if @owner_class.nil? || @method_name.nil?

        rows = @plugin_facts.unit_callee_rows
        return if rows.empty?

        rows.each do |row|
          next unless @plugin_facts.descends_from?(@owner_class, row.receiver)

          apply_unit_callee_row(row)
        end
      end

      # One unit callee row across the unit's format arms: nil targets the plain `<action>.html` implicit
      # render, and one application per arm reaches that arm's own `<action>.<fmt>` convention (#1071) —
      # an arm that answered outright, or one serving every format (`any` / `all`), names nothing.
      def apply_unit_callee_row(row)
        return apply_unit_callee(row, nil) if @format_arms.empty?

        apply_unit_callee(row, nil) unless @dispatch_top_level
        @format_arms.each { |arm| apply_unit_callee(row, arm) }
      end

      # Applies one unit callee row's rule for one target format.
      # @return the {Callee} the edge was recorded for, or nil when the arm (or the format) names nothing
      def apply_unit_callee(row, arm)
        return nil if arm && !arm.conventional?
        return nil if arm&.responded

        format = arm&.format
        callee = CalleeRule.unit(row.callee, owner_class: @owner_class, unit_key: @method_name, format: format)
        return nil if callee.nil?

        @edges << FileCollection::Edge.new(
          receiver_class: callee.receiver, kind: :singleton, selector: callee.selector, self_call: false
        )
        callee
      end

      def plugin_row(node, record)
        receiver = node.receiver
        selector = node.name.to_s
        path = receiver_path(receiver)
        # Nearest-syntax first, and every shape is TRIED rather than selected: `Rails.cache.read` is a
        # receiver path and nothing else, but `ActiveRecord::Base.connection.execute` is both a receiver
        # path (which no plugin rows) and a call on the result of `ActiveRecord::Base.connection` (which
        # rigor-activerecord does row). Returning on the first shape that *applied* rather than the first
        # that *matched* silently lost the second.
        (path && @plugin_facts.path_row(path, selector)) ||
          (path && @plugin_facts.self_path_row(path, selector, @owner_class)) ||
          class_row_for(node, record, selector) ||
          @plugin_facts.result_row(producer_class(receiver), selector)
      end

      def class_row_for(node, record, selector)
        owner, singleton = envelope_target(node, record)
        @plugin_facts.class_row(owner, singleton, selector)
      end

      # The class whose call produced this receiver, for an `on_result:` row: the constant in
      # `UserMailer.welcome(u).deliver_now`, the receiver class the typer had otherwise. Nil unless the
      # receiver is itself a call — a bare local variable says nothing about what made it.
      #
      # Two shapes beyond the constant, because between them they are how mail is actually sent (#456):
      #
      # - **an implicit-self producing call** — `issue_add(user, issue).deliver_later`, which is what a
      #   mailer's own `def self.deliver_issue_add` wrapper looks like in Redmine, 97 call sites of it.
      #   The producer is the unit's own class, which is exactly what an unqualified name resolves
      #   against;
      # - **a builder one link further out** — `AdminMailer.with(recipient: a).new_trends(…).deliver_later!`,
      #   ActionMailer's parameterized form and the spelling Mastodon uses. `with` returns a lazy
      #   `Parameterized::Mailer` no project declares a type for, so the constant is two calls away rather
      #   than one, and stopping at the first link found nothing.
      #
      # The walk is the same heuristic the `on_result:` row already is — "the class that produced this" —
      # applied transitively rather than once. A row still has to match the producer's ancestry AND the
      # selector, so a chain that ends somewhere unrelated contributes nothing rather than a wrong label.
      def producer_class(receiver)
        return nil unless receiver.is_a?(Prism::CallNode)

        inner = receiver.receiver
        return @owner_class if inner.nil?

        Source::ConstantPath.qualified_name(inner) || producer_class(inner) ||
          @calls[receiver]&.receiver_class
      end

      # The receiver expression as the syntax spells it — `"Rails.cache"`, `"self.flash.now"` — or nil when
      # the receiver is not a chain of argument-less sends off a constant or off implicit self. Arguments
      # and blocks disqualify a link: `Rails.cache(x).read` is not the `Rails.cache` a row names, and
      # pretending otherwise would put a proven-looking label on a call nobody wrote.
      def receiver_path(node)
        return nil unless node.is_a?(Prism::CallNode)
        return nil unless node.arguments.nil? && node.block.nil?

        inner = node.receiver
        head =
          if inner.nil? || inner.is_a?(Prism::SelfNode) then SELF_PATH_HEAD
          else
            Source::ConstantPath.qualified_name(inner) || receiver_path(inner)
          end
        head && "#{head}.#{node.name}"
      end

      # The **declared lane at a call site** (#386; ADR-103 WD6). If the callee's own declaration carries
      # an envelope, the bound joins the caller's `≤` lane under an `envelope:` origin, and the returned
      # value is what tells the uncatalogued path the site is bounded rather than unknown.
      #
      # The carrier is nominal and *static*: the class the syntax names for a constant-path receiver, the
      # class the typer projected the receiver to otherwise, and this unit's own class for an
      # implicit-self call — which is the only reason `owner_class` is passed in at all, since
      # {#catalog_target} spells a receiver-less call `Kernel#name`.
      #
      # It runs BESIDE the catalogue, like {#attribute}: a catalogued row states what Ruby's surface
      # proves, an envelope states what the callee promises, and a call that is both reads as both (the
      # rendering rule drops a declared label the proven lane already admits, so the pair never prints
      # twice).
      def import_envelope(node, record)
        return nil if @envelopes.empty?

        owner, singleton = envelope_target(node, record)
        return nil if owner.nil?

        envelope = @envelopes[owner, singleton, node.name.to_s]
        return nil if envelope.nil?

        add_declared(Origin.envelope("#{owner}#{singleton ? '.' : '#'}#{node.name}"), envelope.bound)
        envelope
      end

      # `[owner, singleton]` for the envelope lookup, or `[nil, false]`. Differs from {#catalog_target}
      # in exactly one place, and that place is the point of the method: a receiver-less call resolves
      # against self's ancestry first, so the carrier is the enclosing unit's class rather than the
      # `Kernel` the catalogue reads it as.
      def envelope_target(node, record)
        owner, singleton, implicit = catalog_target(node, record)
        return [@owner_class, @singleton] if implicit

        [owner, singleton]
      end

      # The project's own `effects.attribution:` table, consulted on the same `(owner, selector)` the
      # catalogue is looked up under ({Attribution}).
      #
      # It runs BESIDE the catalogue rather than instead of it, and it never claims the call: attribution
      # answers a different question in a different lane. A catalogued row says what Ruby's own surface
      # proves; an attribution says what the project *claims* about a body Rigor never read, so its labels
      # go to the declared lane and the site keeps a `plugin-attribution` taint — "declared this, and
      # possibly more" (ADR-103 WD6). A call that is both catalogued and attributed honestly reads as both.
      def attribute(node, record)
        return if @attribution.empty?

        owner, singleton, = catalog_target(node, record)
        return if owner.nil?

        key = catalogue_key(owner, singleton, node)
        labels = @attribution[key]
        return if labels.nil?

        add_declared(Origin.attribution(key), labels)
        taint("plugin-attribution", key)
      end

      # The catalogued path. Answers whether the catalogue claimed this call — a claim suppresses the
      # uncatalogued reading, which is what an explicit ∅ row is for.
      #
      # A **row** is authoritative: it states everything that call does, and `mutates: receiver` is how it
      # asks for the ownership judgment on top (`ENV["k"] = v` is `writes-global.env` and deliberately not a
      # receiver mutation; `Time#localtime` is both). A **posture** states nothing about this selector,
      # so the uncatalogued path's own mutation rule applies to it unchanged.
      def claimed_by_catalogue?(node, record)
        owner, singleton, implicit, named = catalog_target(node, record)
        return false if owner.nil?

        entry = Catalog.default.lookup(
          owner, node.name.to_s, singleton: singleton, call_node: node,
                                 posture: posture_allowed?(node, record, implicit, named)
        )
        return false if entry.nil?

        add(Origin.catalogue(catalogue_key(owner, singleton, node)), entry.labels) unless entry.labels.empty?
        classify_mutation(node.receiver) if mutating_catalogued?(node, entry, owner)
        if keeps_project_edge?(entry, implicit)
          # With no record there is no class to key the edge on, so a project override would go unseen (#4441).
          record ? push_edge(record, node.name.to_s, implicit) : taint_unevaluated(node, node.name.to_s)
        end
        true
      end

      # Whether a claimed call still contributes its project edge. Two shapes do, and the summary is
      # then the union of the catalogue's reading and the project definition's:
      #
      # - an IMPLICIT-SELF call, because an unqualified name resolves against self's ancestry first and
      #   a project method of the same name wins at run time. `Kernel#format` is a real row and
      #   `CustomField#format` is a real method, and only the union reads both correctly. (Redmine's
      #   `format.cast_value(…)` is the measured case: the row alone silently cut the callee off.)
      # - a POSTURE answer, which is a class default rather than a statement about this selector, so a
      #   core class the project reopens still propagates its override's summary.
      #
      # An edge that reaches no project definition is dropped by the propagator, so the cost of keeping
      # one is nothing and the cost of dropping one is a missing callee.
      def keeps_project_edge?(entry, implicit)
        entry.posture? || implicit
      end

      def mutating_catalogued?(node, entry, owner)
        entry.mutates_receiver? || (entry.posture? && @mutation.mutating?(node, owner))
      end

      def catalogue_key(owner, singleton, node)
        "#{owner}#{singleton ? '.' : '#'}#{node.name}"
      end

      # Whether the class's default posture may answer here. Three shapes where it may not:
      #
      # - an implicit-self (or `self.`) call, which spells `Kernel#name` and would otherwise colour
      #   every unqualified call in a project body `io`;
      # - a `Dynamic` receiver, where the class the typer projected to is a guess and a default read off
      #   it would be a proven label with nothing proving it (the `dynamic-receiver` taint is the right
      #   answer, and the uncatalogued path records it);
      # - `send` / `call`, whose own taints are the more specific reading ({DEFERRED_SELECTORS}).
      #
      # **Unless the syntax named the class** (#463). The `Dynamic` exclusion exists because a projected
      # receiver class is a guess; a written constant path is not one, and {#catalog_target} already
      # trusts it for the row lookup. Refusing the posture there made the catalogue's reach depend on
      # whether the bundled rbs ships a signature for the constant: `Net::HTTP.get` proved `io.network.http`,
      # while `Net::IMAP.new` proved nothing, because rbs ships `net-http` and not `net-imap`.
      #
      # The site is then **claimed**, and so discharges, like every other catalogue answer. That is not a
      # softening of the `dynamic-receiver` rule but its premise failing: the taint says the class the
      # typer projected is a guess, and on a constant path there is no projection — the receiver of
      # `Net::IMAP.new` is that constant, exactly. What the posture asserts on top is the hand-audited
      # claim the catalogue is made of, the same one `Socket#connect` rests on when the typer did name
      # the receiver. `implicit` and {DEFERRED_SELECTORS} keep their exclusions, which are about what the
      # syntax means rather than about what the typer knew.
      def posture_allowed?(node, record, implicit, named)
        return false if implicit || DEFERRED_SELECTORS.include?(node.name)

        named || !record&.dynamic
      end

      def visit_uncatalogued(node, record, bound = nil)
        return visit_reflective_send(node, record) if REFLECTIVE_SEND.include?(node.name)
        return taint("opaque-callable") if opaque_eval?(node)

        # A write is a write whatever the receiver's type turns out to be, so ownership is classified
        # first and independently of the taints below: `params[:x] = 1` on an untyped `params` is a proven
        # `writes-args` *and* a `dynamic-receiver` taint — "this much, and possibly more".
        #
        # Unless a discharging plugin row already stated it. `session[:user_id] = id` is an index write on
        # an object no Rails app declares a type for, so the ownership judgment can only answer "unknown"
        # and taint; the row answers `writes-global.session` + `rails.session.write`, which is both more precise and
        # already trusted.
        classify_mutation(node.receiver) if !plugin_bound?(bound) && @mutation.mutating?(node, record&.receiver_class)

        # `opaque-callable` is checked before `dynamic-receiver` because it is the more specific reading of
        # the same site: a `.call` the analyzer cannot follow to a body says *what* was unfollowable, where
        # a bare Dynamic receiver says only that the receiver's class was unknown.
        return taint("opaque-callable") if opaque_callable?(node, record)
        return taint_unevaluated(node, node.name.to_s) if unevaluated?(node, record, bound)
        # **Exhaustive by envelope** (#386). A `Dynamic` receiver whose static facet still names a class
        # whose method carries an envelope is not "callee unknown": whatever object arrives, the bound its
        # declaration states is the upper bound of what this call can do, and that declaration is a
        # discharging stratum (ADR-103 WD6 — the project's own, contract- and Liskov-checked; or an
        # accepted signature, whose types are already trusted). So the site keeps its edges into the
        # project definitions the closed world knows and contributes no taint.
        return record_edge(node, record, bound) if record&.dynamic && bound
        return taint("dynamic-receiver", record.cause) if record&.dynamic

        record_edge(node, record, bound)
      end

      def taint_unevaluated(node, selector)
        taint(UNEVALUATED, selector) unless @uncalled&.include?(node)
      end

      # Whether nothing says what this call reaches: it has neither a record nor a bound. A call with no receiver
      # answers false, because {#record_edge} taints it `unresolved-self-call`.
      def unevaluated?(node, record, bound)
        record.nil? && bound.nil? && !node.receiver.nil?
      end

      # Whether `bound` is a plugin row rather than an imported envelope. Only the mutation judgment cares
      # about the difference: an envelope bounds what a CALLEE does and says nothing about whether this
      # call mutates its receiver, while a plugin row is written about the call itself.
      def plugin_bound?(bound)
        bound.is_a?(PluginFacts::Row)
      end

      # `send` / `public_send` / `__send__`: a literal selector is an ordinary edge, a computed one is the
      # `dynamic-send` taint.
      def visit_reflective_send(node, record)
        selector = literal_selector(node.arguments&.arguments&.first)
        return taint("dynamic-send") unless selector

        taint_unevaluated(node, selector) if record.nil?
        # A literal `send` is an ordinary call and nothing bounded it, so it is unclaimed on the same
        # terms as {#record_edge}'s.
        push_edge(record, selector, node.receiver.nil?,
                  unclaimed: true, constant_receiver: constant_receiver?(node.receiver))
        @unclaimed = true if !node.receiver.nil? && !edge_recordable?(record)
      end

      def literal_selector(node)
        node.unescaped if node.is_a?(Prism::SymbolNode) || node.is_a?(Prism::StringNode)
      end

      # A `.call` the analyzer cannot follow to a body. A call on the unit's own block parameter is
      # forwarding (∅ — the block's effects are accounted at the caller's literal), and a call on a
      # project object resolves as an ordinary edge.
      def opaque_callable?(node, record)
        receiver = node.receiver
        return false unless node.name == :call && receiver
        return false if receiver.is_a?(Prism::LambdaNode)
        return false if receiver.is_a?(Prism::LocalVariableReadNode) && receiver.name.to_s == @block_parameter

        record.nil? || record.receiver_class.nil? || %w[Proc Method].include?(record.receiver_class)
      end

      # The edge is recorded speculatively — only the propagator can say whether `(receiver class,
      # selector)` reaches a project definition — and the taint is decided independently, from the typer's
      # own verdict. The two are not exclusive: a call the typer could not resolve still names a receiver
      # class, and an edge that resolves to nothing is silently dropped rather than tainting, because most
      # such calls are ordinary inherited ones the catalogue simply has no row for.
      def record_edge(node, record, bound = nil)
        self_call = node.receiver.nil?
        # #391 — an uncatalogued, unbounded site is a site whose callee nobody described. Whether that
        # matters is the propagator's to decide: if the edge lands on a project definition the closure
        # reads that definition's own summary and the site is fully accounted for. So the bit travels ON
        # the edge, and the unit is marked directly only where there is no edge to carry it.
        unclaimed = bound.nil?
        push_edge(record, node.name.to_s, self_call,
                  unclaimed: unclaimed, constant_receiver: constant_receiver?(node.receiver))
        @unclaimed = true if unclaimed && !self_call && !edge_recordable?(record)
        return unless self_call && (record.nil? || !record.resolved)
        # An envelope on this unit's own class for the very selector the dispatcher declined is the
        # project declaring the method and stating its bound; a discharging plugin row on the framework
        # base class is the plugin doing the same for a method the framework supplies. `render` inside a
        # controller is the case — the dispatcher rightly declines, because the definition is in Action
        # Pack. There is nothing left to be unsure about that the bound does not already answer.
        return if bound

        taint("unresolved-self-call", node.name.to_s)
      end

      def push_edge(record, selector, self_call, unclaimed: false, constant_receiver: false)
        return unless edge_recordable?(record)

        @edges << FileCollection::Edge.new(
          receiver_class: record.receiver_class, kind: record.kind, selector: selector,
          self_call: self_call, unclaimed: unclaimed, constant_receiver: constant_receiver
        )
      end

      # Whether the AUTHOR wrote this receiver as a constant path (#1039). The edge is otherwise keyed on
      # the receiver's type, which cannot tell `Base.new` from `self.class.new` — the same `Singleton[Base]`
      # in both — and the two reach different constructors. Everything else, a bare `self` included, is a
      # receiver whose run-time class may be a subclass.
      def constant_receiver?(receiver)
        receiver.is_a?(Prism::ConstantReadNode) || receiver.is_a?(Prism::ConstantPathNode)
      end

      # Whether {#push_edge} has a receiver to key an edge on. A call whose receiver the typer never
      # named carries nothing the propagator can resolve, so an unclaimed site of that shape marks the
      # unit directly instead of handing the bit to an edge that will not exist (#391).
      def edge_recordable?(record)
        !record.nil? && !record.receiver_class.nil?
      end

      def visit_block_argument(node)
        block = node.block
        return unless block.is_a?(Prism::BlockArgumentNode)

        expression = block.expression
        return if expression.nil? || expression.is_a?(Prism::SymbolNode)
        return if expression.is_a?(Prism::LocalVariableReadNode) && expression.name.to_s == @block_parameter

        taint("opaque-callable")
      end

      def classify_mutation(receiver)
        labels = @mutation.label_for(receiver)
        return taint("unknown-ownership") if labels.nil?

        add(RECEIVER_MUTATION, labels)
      end

      # An `eval` family call carrying code rather than a block, or a bare `binding`. Both hand the
      # analyzer source it will not read; the design note § 5.1 makes them a taint rather than a
      # catalogue row, because there is no upper bound to state.
      def opaque_eval?(node)
        return node.receiver.nil? && node.arguments.nil? if node.name == :binding
        return false unless EVAL_SELECTORS.include?(node.name)

        positional_arity(node).positive?
      end

      # The class the catalogue would look this call up under, as `[owner, singleton, implicit, named]`.
      # Spelled from the syntax where the syntax settles it and from the typer's receiver otherwise;
      # `[nil, …]` when neither does. `named` says the owner came from a **constant path the author wrote**,
      # which is what licenses the posture on a receiver the typer could not resolve ({#posture_allowed?}).
      def catalog_target(node, record)
        receiver = node.receiver
        return ["Kernel", false, true, false] if receiver.nil? || receiver.is_a?(Prism::SelfNode)

        constant = Source::ConstantPath.qualified_name(receiver)
        return [constant, !Catalog.default.object_constant?(constant), false, true] if constant
        return NO_TARGET if record.nil? || record.receiver_class.nil?

        [record.receiver_class, record.kind == :singleton, false, false]
      end

      # The cause of a call the typer never evaluated, so no record says what its receiver is: one in a branch whose
      # condition Rigor folds, or in a position it never types (#4441). The body still contains the call, and an
      # envelope is checked against the code, dead code included (ADR-103 WD1).
      UNEVALUATED = "unevaluated-call"
      private_constant :UNEVALUATED

      NO_TARGET = [nil, false, false, false].freeze
      private_constant :NO_TARGET

      def positional_arity(node)
        node.arguments&.arguments&.count { |argument| !argument.is_a?(Prism::KeywordHashNode) } || 0
      end
    end
  end
end
