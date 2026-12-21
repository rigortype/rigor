# frozen_string_literal: true

module Rigor
  module Inference
    # ADR-139 gate EG2 (#3789): every Prism node class is straight-line, unevaluated, or names the control-flow edges it
    # owns.
    # `spec/rigor/inference/control_flow_edges_spec.rb` fails a node class in no table, a class in two, and a name
    # Prism does not define, so a new Prism node cannot reach the evaluator without a classification. ADR-138 G1
    # classifies the same node classes for run points; the two tables are one enumeration.
    #
    # The edge classes (ADR-139 § "Edges and their sources"):
    #
    # - `raise` — a clause entered after its body raised from any point: rescue, rescue modifier, ensure.
    # - `back` — the entry of a body that may run again: a loop, a repeating block, the body `retry` or `redo`
    #   re-enters.
    # - `exit` — the scope after a loop or a block call.
    # - `arm` — the entry of the next `when` or `in` clause, after the previous one's condition failed.
    # - `join` — a forward merge of arms under `Scope#join`: a conditional, a short-circuit, a conditional or
    #   safe-navigation write, a parameter default.
    # - `jump` — a scope handed to a sink another edge reads (`break`, `next`, `return`).
    # - `deferred` — a body that runs later (ADR-138 WD3).
    # - `frame` — a body evaluated in a frame of its own, which no edge of the enclosing body enters.
    #
    # `RaiseSources` reads the table (ADR-139 E1): its frame walk stops at a `frame`-only or `deferred`-only class.
    module ControlFlowEdges
      KINDS = %i[raise back exit arm join jump deferred frame].freeze

      # Node classes only one Prism major defines. Prism 2.0 replaced 1.x's `MissingNode` with `ErrorRecoveryNode`,
      # which wraps the unexpected node of a syntax-invalid tree, and added `NoBlockParameterNode` for Ruby 4.1's
      # `&nil` parameter. The tables below list each and keep those the loaded Prism defines, so they stay total over
      # both majors the gemspec admits.
      PRISM_MAJOR_ONLY_NODES = %i[MissingNode ErrorRecoveryNode NoBlockParameterNode].freeze

      # `names` without the {PRISM_MAJOR_ONLY_NODES} the loaded Prism does not define.
      def self.defined_in_prism(names)
        names.select { |name| !PRISM_MAJOR_ONLY_NODES.include?(name) || Prism.const_defined?(name, false) }.freeze
      end

      # Node class name => the edges a node of that class owns.
      NODE_EDGES = {
        AndNode: %i[join],
        OrNode: %i[join],
        IfNode: %i[join],
        UnlessNode: %i[join],
        FlipFlopNode: %i[join],
        MatchPredicateNode: %i[join],
        CallNode: %i[join], # safe navigation skips the arguments; a block's edges are BlockNode's
        CallAndWriteNode: %i[join],
        CallOperatorWriteNode: %i[join], # `recv&.m += v` skips the operand when `recv` is nil
        CallOrWriteNode: %i[join],
        IndexAndWriteNode: %i[join],
        IndexOrWriteNode: %i[join],
        LocalVariableAndWriteNode: %i[join],
        LocalVariableOrWriteNode: %i[join],
        InstanceVariableAndWriteNode: %i[join],
        InstanceVariableOrWriteNode: %i[join],
        ClassVariableAndWriteNode: %i[join],
        ClassVariableOrWriteNode: %i[join],
        GlobalVariableAndWriteNode: %i[join],
        GlobalVariableOrWriteNode: %i[join],
        ConstantAndWriteNode: %i[join],
        ConstantOrWriteNode: %i[join],
        ConstantPathAndWriteNode: %i[join],
        ConstantPathOrWriteNode: %i[join],
        OptionalParameterNode: %i[join], # the default runs only when the argument is omitted
        OptionalKeywordParameterNode: %i[join],
        CaseNode: %i[arm join],
        CaseMatchNode: %i[arm join],
        BeginNode: %i[join], # the merge past the body, its `else` and its rescue clauses
        RescueNode: %i[raise],
        RescueModifierNode: %i[raise join],
        EnsureNode: %i[raise],
        RetryNode: %i[back],
        RedoNode: %i[back],
        WhileNode: %i[back exit],
        UntilNode: %i[back exit],
        ForNode: %i[back exit],
        BlockNode: %i[back exit deferred], # by the call's timing: immediate and repeating, after the call, or later
        BreakNode: %i[jump],
        NextNode: %i[jump],
        ReturnNode: %i[jump],
        LambdaNode: %i[deferred],
        PostExecutionNode: %i[deferred],
        ProgramNode: %i[frame],
        PreExecutionNode: %i[frame],
        DefNode: %i[frame],
        ClassNode: %i[frame],
        ModuleNode: %i[frame],
        SingletonClassNode: %i[frame]
      }.transform_values(&:freeze).freeze

      # Node classes that own no edge: their parts run in order, or their owner names the edge (`ElseNode`,
      # `WhenNode`, `InNode`). A node that may raise is still straight-line here: its raise is a source of the
      # enclosing `raise` edge, not an edge of its own.
      STRAIGHT_NODES = %i[
        AliasGlobalVariableNode AliasMethodNode AlternationPatternNode ArgumentsNode ArrayNode ArrayPatternNode
        AssocNode AssocSplatNode BackReferenceReadNode BlockArgumentNode BlockLocalVariableNode BlockParameterNode
        BlockParametersNode CallTargetNode CapturePatternNode ClassVariableOperatorWriteNode ErrorRecoveryNode
        ClassVariableReadNode ClassVariableTargetNode ClassVariableWriteNode ConstantOperatorWriteNode ConstantPathNode
        ConstantPathOperatorWriteNode ConstantPathTargetNode ConstantPathWriteNode ConstantReadNode ConstantTargetNode
        ConstantWriteNode ElseNode EmbeddedStatementsNode EmbeddedVariableNode FalseNode FindPatternNode
        FloatNode ForwardingArgumentsNode ForwardingParameterNode ForwardingSuperNode GlobalVariableOperatorWriteNode
        GlobalVariableReadNode GlobalVariableTargetNode GlobalVariableWriteNode HashNode HashPatternNode ImaginaryNode
        ImplicitNode ImplicitRestNode InNode IndexOperatorWriteNode IndexTargetNode InstanceVariableOperatorWriteNode
        InstanceVariableReadNode InstanceVariableTargetNode InstanceVariableWriteNode IntegerNode
        InterpolatedMatchLastLineNode InterpolatedRegularExpressionNode InterpolatedStringNode InterpolatedSymbolNode
        InterpolatedXStringNode ItLocalVariableReadNode ItParametersNode KeywordHashNode KeywordRestParameterNode
        LocalVariableOperatorWriteNode LocalVariableReadNode LocalVariableTargetNode LocalVariableWriteNode
        MatchLastLineNode MatchRequiredNode MatchWriteNode MissingNode MultiTargetNode MultiWriteNode NilNode
        NoBlockParameterNode NoKeywordsParameterNode NumberedParametersNode NumberedReferenceReadNode ParametersNode
        ParenthesesNode PinnedExpressionNode PinnedVariableNode RangeNode
        RationalNode RegularExpressionNode RequiredKeywordParameterNode RequiredParameterNode RestParameterNode SelfNode
        ShareableConstantNode SourceEncodingNode SourceFileNode SourceLineNode SplatNode StatementsNode StringNode
        SuperNode SymbolNode TrueNode UndefNode WhenNode XStringNode YieldNode
      ].then { |names| defined_in_prism(names) }

      # Node classes whose operand never runs, so it is neither straight-line nor an edge: `defined?(x)` reads what
      # its operand would resolve to without evaluating it.
      UNEVALUATED_NODES = %i[DefinedNode].freeze

      # ADR-138 G1 (#3779, slice R3): the run-point column of the same node classes, read by {RunPoint}. Each class
      # is in exactly one kind, and the kinds together hold every class the edge tables hold; a class in none answers
      # `:foreign` at run time.
      #
      # - `inert` — a leaf: no child node. Its level is `:none`, so it is read as calling no method; an xstring is the
      #   exception named below.
      # - `composite` — the most its children run. The node's own work is read as running nothing.
      # - `call` — a spelled call, which {GuardRebinding.call_runs_foreign_code?} reads.
      # - `implicit_call` — a node that calls a method it does not spell, which
      #   {GuardRebinding.implicit_call_may_rebind?} reads: a local, instance or class variable operator write, an
      #   attribute or index compound write, and a `for` loop.
      # - `definition` — runs nothing where it is written.
      # - `foreign` — runs code the method does not show: `yield`, `super`.
      #
      # The column holds the answers {GuardRebinding} gave before R3, so some classes run a method their kind does not
      # read. Slice R4 (WD1 item 2) reclassifies each:
      #
      # - an xstring (`XStringNode`, filed `inert`), which runs ``Kernel#` ``;
      # - interpolation (`Interpolated*Node`, `EmbeddedStatementsNode`), a splat, a double splat, a block-pass, a
      #   multiple assignment, `when`, `in`, a range, a hash key, a rescue match and `defined?`;
      # - the operator writes of a global or a constant (`GlobalVariableOperatorWriteNode`,
      #   `ConstantOperatorWriteNode`, `ConstantPathOperatorWriteNode`), which call their operator;
      # - an attribute or index target of a multiple assignment (`CallTargetNode`, `IndexTargetNode`), which calls
      #   the writer;
      # - a `def` with a receiver (`def obj.m`), filed `definition` with every `def`, whose receiver runs where it is
      #   written;
      # - `expr in pattern` and `expr => pattern` (`MatchPredicateNode`, `MatchRequiredNode`), which call `===`,
      #   `deconstruct` and `deconstruct_keys`.
      #
      # An `END` body, a class body and a `BEGIN` body are composites: the scan reads their statements where they are
      # written.
      RUN_POINT_KINDS = %i[inert composite call implicit_call definition foreign].freeze
      RUN_POINTS = {
        inert: %i[
          BackReferenceReadNode BlockLocalVariableNode BlockParameterNode ClassVariableReadNode ClassVariableTargetNode
          ConstantReadNode ConstantTargetNode FalseNode FloatNode ForwardingArgumentsNode ForwardingParameterNode
          GlobalVariableReadNode GlobalVariableTargetNode ImplicitRestNode InstanceVariableReadNode
          InstanceVariableTargetNode IntegerNode ItLocalVariableReadNode ItParametersNode KeywordRestParameterNode
          LocalVariableReadNode LocalVariableTargetNode MatchLastLineNode MissingNode NilNode NoBlockParameterNode
          NoKeywordsParameterNode NumberedParametersNode NumberedReferenceReadNode RationalNode RedoNode
          RegularExpressionNode RequiredKeywordParameterNode RequiredParameterNode RestParameterNode RetryNode SelfNode
          SourceEncodingNode SourceFileNode SourceLineNode StringNode SymbolNode TrueNode XStringNode
        ],
        composite: %i[
          AliasGlobalVariableNode AliasMethodNode AlternationPatternNode AndNode ArgumentsNode ArrayNode
          ArrayPatternNode AssocNode AssocSplatNode BeginNode BlockArgumentNode BlockNode BlockParametersNode BreakNode
          CallTargetNode CapturePatternNode CaseMatchNode CaseNode ClassNode ClassVariableAndWriteNode
          ClassVariableOrWriteNode ClassVariableWriteNode ConstantAndWriteNode ConstantOperatorWriteNode
          ConstantOrWriteNode ConstantPathAndWriteNode ConstantPathNode ConstantPathOperatorWriteNode
          ConstantPathOrWriteNode ConstantPathTargetNode ConstantPathWriteNode ConstantWriteNode DefinedNode ElseNode
          EmbeddedStatementsNode EmbeddedVariableNode EnsureNode ErrorRecoveryNode FindPatternNode FlipFlopNode
          GlobalVariableAndWriteNode GlobalVariableOperatorWriteNode GlobalVariableOrWriteNode GlobalVariableWriteNode
          HashNode HashPatternNode IfNode ImaginaryNode ImplicitNode InNode IndexTargetNode
          InstanceVariableAndWriteNode InstanceVariableOrWriteNode InstanceVariableWriteNode
          InterpolatedMatchLastLineNode InterpolatedRegularExpressionNode InterpolatedStringNode
          InterpolatedSymbolNode InterpolatedXStringNode KeywordHashNode LocalVariableAndWriteNode
          LocalVariableOrWriteNode LocalVariableWriteNode MatchPredicateNode MatchRequiredNode MatchWriteNode
          ModuleNode MultiTargetNode MultiWriteNode NextNode OptionalKeywordParameterNode OptionalParameterNode OrNode
          ParametersNode ParenthesesNode PinnedExpressionNode PinnedVariableNode PostExecutionNode PreExecutionNode
          ProgramNode RangeNode RescueModifierNode RescueNode ReturnNode ShareableConstantNode SingletonClassNode
          SplatNode StatementsNode UndefNode UnlessNode UntilNode WhenNode WhileNode
        ],
        call: %i[CallNode],
        implicit_call: %i[
          CallAndWriteNode CallOperatorWriteNode CallOrWriteNode ClassVariableOperatorWriteNode ForNode
          IndexAndWriteNode IndexOperatorWriteNode IndexOrWriteNode InstanceVariableOperatorWriteNode
          LocalVariableOperatorWriteNode
        ],
        definition: %i[DefNode LambdaNode],
        foreign: %i[ForwardingSuperNode SuperNode YieldNode]
      }.transform_values { |names| defined_in_prism(names) }.freeze
    end
  end
end
