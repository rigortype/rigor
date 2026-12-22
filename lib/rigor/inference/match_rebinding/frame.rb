# frozen_string_literal: true

require "prism"

require_relative "../../source/block_parameter"
require_relative "../../source/node_children"
require_relative "../../typing_state"

module Rigor
  module Inference
    module MatchRebinding
      # The frame a body runs in, stamped on its entry scope ({Scope#with_match_frame}) and shared by every scope
      # derived from it, blocks included, since they run in the same frame. Each answer is computed on the first
      # ask — only code run while a match global is narrowed asks — and kept for the rest of the body: whether the
      # body makes a matching closure, whether its implicit-self calls keep the reset ({#self_call_fallback?}), the
      # method's forwarded `&block` name, and {MatchRebinding.may_match?} per node ({#memo}). The same slot holds
      # `$_` (issue #1359), whose frame-wide answers ({#last_line_closure?}, {#last_line_fallback?}) are kept here
      # too, asked only while `$_` is narrowed.
      class Frame
        # ADR-129 G4 — the frame's extensional caches. A scan is keyed on its node (and reading kind) and on the scope's
        # local and instance-variable tables by identity, the inputs a lookup argument's answer reads; the rest of what
        # it reads through the scope (constant resolution over the lexical nesting, discovery and environment) is fixed
        # for the body the frame runs. The other three read the body and the parameters alone.
        TypingState.memo_field(self, :@scans, :@kind_scans, :@self_call_fallback,
                               reason: "keyed on the node and the scope's locals and ivars tables by identity; the " \
                                       "other scope inputs a scan reads are fixed for the frame's body")
        TypingState.memo_field(self, :@forwarded_block, :@body_locals, :@parameter_names, :@loop_writes,
                               reason: "functions of the frame's body and parameters alone")

        # The body the frame runs, which issue #2555's escape scan reads ({ConstructionEscape.escaped?}).
        attr_reader :body
        # The method's parameters (nil for a class, module or file body), which issue #2608's holder scan reads for a
        # zero-argument `super` ({RemoverHolderScan}).
        attr_reader :parameters

        # The nodes that bind a local in a body: the writes, and a block's, lambda's, `rescue`'s or pattern's own
        # parameters and targets.
        LOCAL_BINDINGS = Set[
          Prism::LocalVariableWriteNode, Prism::LocalVariableOperatorWriteNode, Prism::LocalVariableOrWriteNode,
          Prism::LocalVariableAndWriteNode, Prism::LocalVariableTargetNode, Prism::RequiredParameterNode,
          Prism::OptionalParameterNode, Prism::RestParameterNode, Prism::RequiredKeywordParameterNode,
          Prism::OptionalKeywordParameterNode, Prism::KeywordRestParameterNode, Prism::BlockParameterNode,
          Prism::BlockLocalVariableNode
        ].freeze
        private_constant :LOCAL_BINDINGS

        # The writes of the other variables a `===` receiver may read (issue #4085).
        VARIABLE_WRITES = (LOCAL_BINDINGS | Set[
          Prism::InstanceVariableWriteNode, Prism::InstanceVariableOperatorWriteNode,
          Prism::InstanceVariableOrWriteNode, Prism::InstanceVariableAndWriteNode, Prism::InstanceVariableTargetNode,
          Prism::GlobalVariableWriteNode, Prism::GlobalVariableOperatorWriteNode, Prism::GlobalVariableOrWriteNode,
          Prism::GlobalVariableAndWriteNode, Prism::GlobalVariableTargetNode, Prism::ClassVariableWriteNode,
          Prism::ClassVariableOperatorWriteNode, Prism::ClassVariableOrWriteNode, Prism::ClassVariableAndWriteNode,
          Prism::ClassVariableTargetNode
        ]).freeze
        LOOPS = Set[Prism::WhileNode, Prism::UntilNode, Prism::ForNode].freeze
        private_constant :VARIABLE_WRITES, :LOOPS

        # The names of the variables `node` writes, at any depth, added to `names`.
        def self.written_names(node, names = Set.new)
          return names if node.nil?

          names << node.name if VARIABLE_WRITES.include?(node.class) && node.name
          node.rigor_each_child { |child| written_names(child, names) }
          names
        end

        # @param parameters — a method's parameters, whose default expressions run in its frame; nil for a class,
        #   module or file body.
        def initialize(body, parameters = nil)
          @body = body
          @parameters = parameters
          @matching_closure = nil
          @self_call_fallback = nil
          @forwarded_block = nil
          @scans = nil
          @last_line_closure = nil
          @last_line_fallback = nil
          @body_locals = nil
          @parameter_names = nil
          @loop_writes = nil
        end

        # Issue #4085 — true when a `while`, `until` or `for` around `node`, in its condition or body, writes one of
        # the variables `names`: a later pass may run `node` with another value than the flow type read at it.
        def loop_rebinds?(node, names)
          offset = node.location.start_offset
          (@loop_writes ||= collect_loop_writes(@body, [])).any? do |range, written|
            range.cover?(offset) && names.intersect?(written)
          end
        end

        def matching_closure?(scope = nil)
          if @matching_closure.nil?
            @matching_closure = MatchRebinding.matching_closure?(@body, scope) ||
                                MatchRebinding.matching_closure?(@parameters, scope)
          end
          @matching_closure
        end

        # True when an implicit-self call in this frame forgets the match globals as it did before issue #1364,
        # because the body or a parameter default hands the frame's slot to code the analyzer does not trace
        # ({MatchRebinding.self_call_fallback?}). Kept as {#memo} keeps a scan: the broad reading resolves constants
        # and the variables a lookup argument names through `scope`.
        def self_call_fallback?(scope = nil)
          return fallback_in_frame?(scope) if scope.nil?

          kept = @self_call_fallback
          return kept[2] if kept && kept[0].equal?(scope.locals) && kept[1].equal?(scope.ivars)

          result = fallback_in_frame?(scope)
          @self_call_fallback = [scope.locals, scope.ivars, result]
          result
        end

        # {#matching_closure?} for `$_` ({LastLine.closure?}).
        def last_line_closure?(scope = nil)
          if @last_line_closure.nil?
            @last_line_closure = LastLine.closure?(@body, scope) || LastLine.closure?(@parameters, scope)
          end
          @last_line_closure
        end

        # {#self_call_fallback?} for `$_` ({LastLine.fallback?}). Its reading is by name alone, so it is kept once.
        def last_line_fallback?(scope = nil)
          if @last_line_fallback.nil?
            block_name = block_parameter_name
            @last_line_fallback = LastLine.fallback?(@body, block_name, scope) ||
                                  LastLine.fallback?(@parameters, block_name, scope)
          end
          @last_line_fallback
        end

        # True when `name` is the method's own `&block` parameter and the body never binds that name — no write, no
        # block or lambda parameter shadowing it — so every read of it in the frame is the block the caller passed,
        # which the caller made in its own frame.
        def forwarded_block?(name)
          @forwarded_block = forwarded_block_name || false if @forwarded_block.nil?
          @forwarded_block == name
        end

        # Issue #2354 — whether `name` is a local of the frame's own body: the body binds it (a write, or a block's,
        # lambda's, `rescue`'s or pattern's own parameter or target) and no parameter of the method names it. A
        # method parameter is the caller's object wherever the body also writes the name (`h = h.dup if f`, a
        # later `h = {}`), so it never counts. Kept per name for the rest of the body.
        def body_local?(name)
          bound = (@body_locals ||= {})
          return bound[name] if bound.key?(name)

          bound[name] = !parameter_names.include?(name) && binds_local?(@body, name)
        end

        # Issue #1157 — whether a call's `&expr` block argument hands on the block THIS method was called with: the
        # anonymous `&` of a method that declares an anonymous `&` parameter, or {#forwarded_block?} for `&name`.
        # Anything else (`&:sym`, a proc made here, a rebound name) is a block of this frame's own making.
        def forwards_block?(block_argument)
          expression = block_argument.expression
          case expression
          when nil then anonymous_block_parameter?
          when Prism::LocalVariableReadNode then forwarded_block?(expression.name)
          else false
          end
        end

        # The scan of `node` under `scope`, kept while `scope`'s local and instance-variable tables are the same
        # objects: a lookup argument's answer reads them ({MatchRebinding.may_match?}), and a rebuild that leaves
        # them alone passes the same tables on. `kind` keeps another reading of the same node apart (issue #1365:
        # {MatchRebinding.operands_may_rebind?}, and the code an eval runs), which the statement pass and each
        # typing pass over the call ask again.
        def memo(node, scope, kind = nil)
          scans = kind.nil? ? (@scans ||= {}.compare_by_identity) : kind_scans(kind)
          locals = scope.locals
          ivars = scope.ivars
          kept = scans[node]
          return kept[2] if kept && kept[0].equal?(locals) && kept[1].equal?(ivars)

          result = yield
          scans[node] = [locals, ivars, result]
          result
        end

        private

        # The loops of a nested `def` are collected too: no call of this frame lies inside one's range.
        def collect_loop_writes(node, loops)
          return loops if node.nil?

          if LOOPS.include?(node.class)
            location = node.location
            loops << [location.start_offset...location.end_offset, Frame.written_names(node)]
          end
          node.rigor_each_child { |child| collect_loop_writes(child, loops) }
          loops
        end

        def kind_scans(kind)
          tables = (@kind_scans ||= {})
          tables[kind] ||= {}.compare_by_identity
        end

        def fallback_in_frame?(scope)
          block_name = block_parameter_name
          MatchRebinding.self_call_fallback?(@body, block_name, scope) ||
            MatchRebinding.self_call_fallback?(@parameters, block_name, scope)
        end

        def forwarded_block_name
          name = block_parameter_name
          return nil if name.nil? || binds_local?(@body, name)

          name
        end

        # True when the method declares a bare `&` parameter, which only an anonymous `&` argument can read.
        def anonymous_block_parameter?
          block = Source::BlockParameter.of(@parameters)
          !block.nil? && block.name.nil?
        end

        # The names the method's own parameters bind: positional (destructured ones included), optional, rest,
        # keyword, keyword-rest and block. Empty for a class, module or file body.
        def parameter_names
          @parameter_names ||= begin
            parameters = @parameters
            names = Set.new
            if parameters.is_a?(Prism::ParametersNode)
              [*parameters.requireds, *parameters.optionals, parameters.rest, *parameters.posts,
               *parameters.keywords, parameters.keyword_rest, parameters.block].each do |parameter|
                collect_parameter_names(parameter, names)
              end
            end
            names.freeze
          end
        end

        def collect_parameter_names(node, names)
          case node
          when Prism::MultiTargetNode
            [*node.lefts, node.rest, *node.rights].each { |target| collect_parameter_names(target, names) }
          when Prism::SplatNode then collect_parameter_names(node.expression, names)
          else
            name = node.respond_to?(:name) ? node.name : nil
            names << name if name
          end
        end

        # The method's own `&block` parameter's name, or nil.
        def block_parameter_name
          Source::BlockParameter.name_of(@parameters)
        end

        # `node` is a body or one of its descendants; a method with an empty body passes nil.
        def binds_local?(node, name)
          return false if node.nil?
          return true if LOCAL_BINDINGS.include?(node.class) && node.name == name
          return false if OWN_FRAME_NODES.include?(node.class)

          found = false
          node.rigor_each_child { |child| found ||= binds_local?(child, name) }
          found
        end
      end
    end
  end
end
