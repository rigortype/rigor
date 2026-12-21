# frozen_string_literal: true

require "prism"

require_relative "../../source/reflective_call"

module Rigor
  module References
    class ShapeWalk
      # The three tables WD6's closure specs read: which arm claims each Prism node kind's name-bearing bytes, which
      # kinds are declared irrelevant, and which kinds call a method without spelling its name.
      # `spec/rigor/references/shape_walk/tables_spec.rb` fails on a Prism node kind none of them decides.
      module Tables
        # The location fields that hold a name or a literal's content. Every other location field is syntax.
        CONTENT_LOCATIONS = %i[content_loc value_loc message_loc name_loc].freeze

        VARIABLE_SHAPES = {
          local: [
            Prism::LocalVariableReadNode, Prism::LocalVariableWriteNode, Prism::LocalVariableTargetNode,
            Prism::LocalVariableAndWriteNode, Prism::LocalVariableOrWriteNode, Prism::LocalVariableOperatorWriteNode,
            Prism::ItLocalVariableReadNode, Prism::RequiredParameterNode, Prism::OptionalParameterNode,
            Prism::RequiredKeywordParameterNode, Prism::OptionalKeywordParameterNode, Prism::RestParameterNode,
            Prism::KeywordRestParameterNode, Prism::BlockParameterNode, Prism::BlockLocalVariableNode
          ],
          ivar: [
            Prism::InstanceVariableReadNode, Prism::InstanceVariableWriteNode, Prism::InstanceVariableTargetNode,
            Prism::InstanceVariableAndWriteNode, Prism::InstanceVariableOrWriteNode,
            Prism::InstanceVariableOperatorWriteNode
          ],
          cvar: [
            Prism::ClassVariableReadNode, Prism::ClassVariableWriteNode, Prism::ClassVariableTargetNode,
            Prism::ClassVariableAndWriteNode, Prism::ClassVariableOrWriteNode, Prism::ClassVariableOperatorWriteNode
          ],
          gvar: [
            Prism::GlobalVariableReadNode, Prism::GlobalVariableWriteNode, Prism::GlobalVariableTargetNode,
            Prism::GlobalVariableAndWriteNode, Prism::GlobalVariableOrWriteNode, Prism::GlobalVariableOperatorWriteNode
          ],
          constant: [
            Prism::ConstantReadNode, Prism::ConstantWriteNode, Prism::ConstantTargetNode, Prism::ConstantAndWriteNode,
            Prism::ConstantOrWriteNode, Prism::ConstantOperatorWriteNode, Prism::ConstantPathNode,
            Prism::ConstantPathTargetNode
          ]
        }.flat_map { |shape, kinds| kinds.map { |kind| [kind, shape] } }.to_h.freeze

        # Literal kinds whose words are prose: a regexp and a command string.
        PROSE_SHAPES = {
          Prism::RegularExpressionNode => :regexp_word,
          Prism::MatchLastLineNode => :regexp_word,
          Prism::XStringNode => :xstring_word
        }.freeze

        # Leaf nodes whose whole location is a keyword.
        KEYWORD_LEAVES = [
          Prism::NilNode, Prism::TrueNode, Prism::FalseNode, Prism::SelfNode, Prism::SourceFileNode,
          Prism::SourceLineNode, Prism::SourceEncodingNode, Prism::RedoNode, Prism::RetryNode
        ].freeze

        # Node kind (or `:comment` / `:data` for the parse result's comments and `__END__` section) => the
        # {ShapeWalk} method that claims its name-bearing bytes.
        ARMS = {
          Prism::CallNode => :call_arm,
          Prism::CallAndWriteNode => :compound_call_arm,
          Prism::CallOrWriteNode => :compound_call_arm,
          Prism::CallOperatorWriteNode => :compound_call_arm,
          Prism::CallTargetNode => :call_target_arm,
          Prism::DefNode => :def_arm,
          Prism::SuperNode => :super_arm,
          Prism::ForwardingSuperNode => :super_arm,
          Prism::StringNode => :string_arm,
          Prism::SymbolNode => :symbol_arm,
          Prism::ImplicitNode => :implicit_arm,
          **PROSE_SHAPES.keys.to_h { |kind| [kind, :prose_arm] },
          **VARIABLE_SHAPES.keys.to_h { |kind| [kind, :variable_arm] },
          **KEYWORD_LEAVES.to_h { |kind| [kind, :keyword_arm] },
          comment: :claim_comment_arm,
          data: :claim_data_arm
        }.freeze

        # Kinds with a name-bearing field, or whose location is their own token, that need no arm, each with why.
        IRRELEVANT = {
          Prism::BackReferenceReadNode => "`$&`, `$'`: no identifier byte",
          Prism::NumberedReferenceReadNode => "`$1`: no identifier stem",
          Prism::BlockNode => "`locals` lists names its parameter nodes spell",
          Prism::LambdaNode => "`locals` lists names its parameter nodes spell",
          Prism::BlockParametersNode => "`locals` lists the block-local nodes that spell them",
          Prism::ProgramNode => "`locals` lists names their write nodes spell",
          Prism::ClassNode => "`name` is spelled by the `constant_path` child; `locals` as above",
          Prism::ModuleNode => "`name` is spelled by the `constant_path` child; `locals` as above",
          Prism::SingletonClassNode => "`locals` lists names their write nodes spell",
          Prism::ConstantPathOperatorWriteNode => "`binary_operator` is an operator; the path is a child",
          Prism::IndexOperatorWriteNode => "`binary_operator` is an operator",
          Prism::IntegerNode => "starts with a digit, so holds no identifier-boundary stem",
          Prism::FloatNode => "starts with a digit, so holds no identifier-boundary stem",
          Prism::RationalNode => "starts with a digit, so holds no identifier-boundary stem",
          Prism::ForwardingArgumentsNode => "`...`: no identifier byte",
          Prism::ForwardingParameterNode => "`...`: no identifier byte",
          Prism::ImplicitRestNode => "`,` in `|a,|`: no identifier byte",
          Prism::ItParametersNode => "spells nothing; `it` reads are `ItLocalVariableReadNode`",
          Prism::NumberedParametersNode => "spells nothing; `_1` reads are local reads",
          # Prism 1.x only (see PRISM_MAJOR_ONLY_NODES); 2.x's `ErrorRecoveryNode` has a child, so needs no decision.
          **(if Prism.const_defined?(:MissingNode, false)
               { Prism.const_get(:MissingNode) => "only in a tree with errors, whose matches are `mention.unparsed`" }
             else
               {}
             end)
        }.freeze

        # WD6 name-implicit closure: node kind => the names it calls without spelling them. `:enclosing_def` is the
        # name of the `def` around it (a `super` row); `:binary_operator` is the node's own operator field. Every fixed
        # name here must be in the generated protocol table (R5a).
        NAME_IMPLICIT = Ractor.make_shareable(
          {
            Prism::SuperNode => %i[enclosing_def],
            Prism::ForwardingSuperNode => %i[enclosing_def],
            Prism::CallNode => %i[call], # `recv.()` only; every other call spells its name
            Prism::IndexAndWriteNode => %i[[] []=],
            Prism::IndexOrWriteNode => %i[[] []=],
            Prism::IndexOperatorWriteNode => %i[[] []= binary_operator],
            Prism::IndexTargetNode => %i[[]=],
            Prism::LocalVariableOperatorWriteNode => %i[binary_operator],
            Prism::InstanceVariableOperatorWriteNode => %i[binary_operator],
            Prism::ClassVariableOperatorWriteNode => %i[binary_operator],
            Prism::GlobalVariableOperatorWriteNode => %i[binary_operator],
            Prism::ConstantOperatorWriteNode => %i[binary_operator const_added],
            Prism::ConstantPathOperatorWriteNode => %i[binary_operator const_added],
            Prism::CallOperatorWriteNode => %i[binary_operator],
            Prism::InterpolatedStringNode => %i[to_s],
            Prism::InterpolatedSymbolNode => %i[to_s],
            Prism::InterpolatedXStringNode => %i[to_s `],
            Prism::InterpolatedRegularExpressionNode => %i[to_s],
            Prism::InterpolatedMatchLastLineNode => %i[to_s =~],
            Prism::EmbeddedStatementsNode => %i[to_s],
            Prism::EmbeddedVariableNode => %i[to_s],
            Prism::XStringNode => %i[`],
            Prism::MatchLastLineNode => %i[=~],
            Prism::MatchWriteNode => %i[=~],
            Prism::SplatNode => %i[to_a],
            Prism::AssocSplatNode => %i[to_hash],
            Prism::BlockArgumentNode => %i[to_proc],
            Prism::ForNode => %i[each],
            Prism::WhenNode => %i[===],
            Prism::RescueNode => %i[===],
            Prism::RescueModifierNode => %i[===],
            Prism::CaseMatchNode => %i[===],
            Prism::MatchPredicateNode => %i[===],
            Prism::MatchRequiredNode => %i[===],
            Prism::ArrayPatternNode => %i[deconstruct],
            Prism::FindPatternNode => %i[deconstruct],
            Prism::HashPatternNode => %i[deconstruct_keys],
            Prism::MultiWriteNode => %i[to_ary],
            Prism::MultiTargetNode => %i[to_ary],
            Prism::RangeNode => %i[<=>],
            Prism::DefinedNode => %i[respond_to_missing?],
            Prism::DefNode => %i[method_added singleton_method_added],
            Prism::AliasMethodNode => %i[method_added],
            Prism::UndefNode => %i[method_undefined],
            Prism::ClassNode => %i[inherited const_added],
            Prism::ModuleNode => %i[const_added],
            Prism::ConstantWriteNode => %i[const_added],
            Prism::ConstantOrWriteNode => %i[const_added],
            Prism::ConstantAndWriteNode => %i[const_added],
            Prism::ConstantPathWriteNode => %i[const_added],
            Prism::ConstantPathOrWriteNode => %i[const_added],
            Prism::ConstantPathAndWriteNode => %i[const_added]
          }
        )

        # Node kinds only one Prism major defines: `MissingNode` is 1.x's; 2.0 replaced it with `ErrorRecoveryNode` and
        # added `NoBlockParameterNode` (`&nil`). A table lists each, and keeps those the loaded Prism defines.
        PRISM_MAJOR_ONLY_NODES = %i[MissingNode ErrorRecoveryNode NoBlockParameterNode].freeze

        # Every other node kind, declared to call nothing it does not spell.
        NO_IMPLICIT_CALL = %i[
          AliasGlobalVariableNode AlternationPatternNode AndNode ArgumentsNode ArrayNode AssocNode
          BackReferenceReadNode BeginNode BlockLocalVariableNode BlockNode BlockParameterNode BlockParametersNode
          BreakNode CallAndWriteNode CallOrWriteNode CallTargetNode CapturePatternNode CaseNode
          ClassVariableAndWriteNode ClassVariableOrWriteNode ClassVariableReadNode ClassVariableTargetNode
          ClassVariableWriteNode ConstantPathNode ConstantPathTargetNode ConstantReadNode ConstantTargetNode ElseNode
          EnsureNode ErrorRecoveryNode FalseNode FlipFlopNode FloatNode ForwardingArgumentsNode ForwardingParameterNode
          GlobalVariableAndWriteNode GlobalVariableOrWriteNode GlobalVariableReadNode GlobalVariableTargetNode
          GlobalVariableWriteNode HashNode IfNode ImaginaryNode ImplicitNode ImplicitRestNode InNode
          InstanceVariableAndWriteNode InstanceVariableOrWriteNode InstanceVariableReadNode InstanceVariableTargetNode
          InstanceVariableWriteNode IntegerNode ItLocalVariableReadNode ItParametersNode KeywordHashNode
          KeywordRestParameterNode LambdaNode LocalVariableAndWriteNode LocalVariableOrWriteNode LocalVariableReadNode
          LocalVariableTargetNode LocalVariableWriteNode MissingNode NextNode NilNode NoBlockParameterNode
          NoKeywordsParameterNode NumberedParametersNode NumberedReferenceReadNode OptionalKeywordParameterNode
          OptionalParameterNode OrNode
          ParametersNode ParenthesesNode PinnedExpressionNode PinnedVariableNode PostExecutionNode PreExecutionNode
          ProgramNode RationalNode RedoNode RegularExpressionNode RequiredKeywordParameterNode RequiredParameterNode
          RestParameterNode RetryNode ReturnNode SelfNode ShareableConstantNode SingletonClassNode SourceEncodingNode
          SourceFileNode SourceLineNode StatementsNode StringNode SymbolNode TrueNode UnlessNode UntilNode WhileNode
          YieldNode
        ].filter_map do |name|
          next if PRISM_MAJOR_ONLY_NODES.include?(name) && !Prism.const_defined?(name, false)

          Prism.const_get(name)
        end.freeze

        # Receiver constant => calls on it that compile a String argument as Ruby (WD5's code consumers beyond the
        # string evaluators ADR-132 lists).
        CODE_CONSUMERS = Ractor.make_shareable(
          {
            ERB: %i[new],
            InstructionSequence: %i[compile compile_prism compile_parsey]
          }
        )

        # Node kind => its location fields that are syntax rather than a name or a literal's content.
        SYNTAX_FIELDS = Prism.constants.filter_map do |constant|
          kind = Prism.const_get(constant)
          next unless kind.is_a?(Class) && kind < Prism::Node

          fields = Prism::Reflection.fields_for(kind).filter_map do |field|
            location = field.is_a?(Prism::Reflection::LocationField) ||
                       field.is_a?(Prism::Reflection::OptionalLocationField)
            field.name if location && !CONTENT_LOCATIONS.include?(field.name)
          end
          [kind, fields.freeze]
        end.to_h.freeze

        module_function

        # True when `call` may compile its String arguments as Ruby: a string evaluator called directly, or through a
        # sender or handle the seam reads (`send(:eval, …)`, `method(:eval).call(…)`, or a name no literal fixes,
        # which may be one), or a listed call on a listed receiver constant.
        def code_consumer?(call)
          evaluators = Source::ReflectiveCall::Spellings::STRING_EVALUATORS
          return true if evaluators.include?(call.name)

          invocation = Source::ReflectiveCall.invocation(call)
          return true if invocation && evaluators.any? { |name| Source::ReflectiveCall.may_name?(invocation, name) }

          receiver = call.receiver
          return false unless receiver.is_a?(Prism::ConstantReadNode) || receiver.is_a?(Prism::ConstantPathNode)

          CODE_CONSUMERS.fetch(receiver.name, []).include?(call.name)
        end

        # The location fields of `kind` that are syntax rather than a name or a literal's content.
        def syntax_location_fields(kind) = SYNTAX_FIELDS.fetch(kind, [])
      end
    end
  end
end
