# frozen_string_literal: true

require "prism"

require_relative "../../../scope/discovery_index"
require_relative "../../../source/reflective_call"
require_relative "../../../source/symbol_name"

module Rigor
  module Inference
    module ScopeIndexer
      module SurfaceWrites
        # The bound a local gives a receiver or a verb's name (ADR-137 WD2, the bound #3761 fixed): its write set, a
        # mixin hook's parameter, or a block parameter whose block says what it yields. A local is bounded only when
        # every write of it is a plain assignment and no call in its scope can rebind it without spelling a write.
        module Locals
          # The calls whose block parameter is the receiver (`tap`, `then`) or an element of it (an array literal).
          RECEIVER_YIELDERS = Set[:tap, :then].freeze
          ELEMENT_YIELDERS = Set[:each, :map, :each_with_index].freeze
          # The calls that can rebind a local without spelling a write: `binding` and `local_variable_set`, and the
          # string evaluators.
          REBINDERS = (Source::ReflectiveCall::Spellings::STRING_EVALUATORS | Set[:binding, :local_variable_set]).freeze
          # The nodes that write a local or declare it.
          LOCAL_WRITES = [Prism::LocalVariableWriteNode, Prism::LocalVariableTargetNode,
                          Prism::LocalVariableOperatorWriteNode, Prism::LocalVariableOrWriteNode,
                          Prism::LocalVariableAndWriteNode, Prism::RequiredParameterNode, Prism::OptionalParameterNode,
                          Prism::RestParameterNode, Prism::KeywordRestParameterNode, Prism::BlockParameterNode,
                          Prism::RequiredKeywordParameterNode, Prism::OptionalKeywordParameterNode,
                          Prism::BlockLocalVariableNode].freeze
          # The scopes a local's writes are not read through: a local of the enclosing body is not visible there.
          SCOPE_GATES = [Prism::DefNode, Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode].freeze
          CLOSURES = [Prism::BlockNode, Prism::LambdaNode].freeze

          private

          # The target a local bounds: its write set, a hook's parameter, or a block parameter whose block says what
          # it yields. The frame that declares it is the one its `depth` names.
          def local_target(node)
            return TOP unless node.is_a?(Prism::LocalVariableReadNode)

            index = @frames.size - 1 - node.depth
            return TOP if index.negative?

            declaring = @frames[index]
            key = [declaring.node.node_id, node.name]
            return @memo[key] if @memo.key?(key)

            @memo[key] = TOP # a cycle (`a = b; b = a`) is no bound
            @memo[key] = at_frame(index) { declared_target(declaring, index, node.name) }
          end

          def declared_target(declaring, index, name)
            scope = declaring.node
            if CLOSURES.any? { |kind| scope.is_a?(kind) } && parameter_names(scope).include?(name)
              return block_parameter_target(declaring, index, name)
            end
            return hook_parameter_target(declaring, name) if scope.is_a?(Prism::DefNode) &&
                                                             parameter_names(scope).include?(name)

            write_set_target(scope, name)
          end

          def parameter_names(scope)
            unless scope.is_a?(Prism::DefNode) || scope.is_a?(Prism::BlockNode) || scope.is_a?(Prism::LambdaNode)
              return []
            end

            parameters = scope.parameters
            parameters = parameters.parameters if parameters.is_a?(Prism::BlockParametersNode)
            return [] unless parameters.is_a?(Prism::ParametersNode)

            parameters.compact_child_nodes.flat_map do |child|
              child.respond_to?(:name) ? [child.name] : []
            end
          end

          def first_required(scope)
            return nil unless scope.is_a?(Prism::DefNode) || scope.is_a?(Prism::BlockNode)

            parameters = scope.parameters
            parameters = parameters.parameters if parameters.is_a?(Prism::BlockParametersNode)
            first = parameters.requireds.first if parameters.is_a?(Prism::ParametersNode)
            first.name if first.is_a?(Prism::RequiredParameterNode)
          end

          # The block's first parameter, written nowhere else in the block: the class a factory block makes, the
          # receiver of `tap` / `then`, an element of an all-constant array literal under `each` / `map`.
          def block_parameter_target(declaring, index, name)
            scope = declaring.node
            call = declaring.extra
            return TOP unless scope.is_a?(Prism::BlockNode) && call && first_required(scope) == name
            return TOP unless writes(scope, name).size == 1 && !rebinder?(scope)
            return declaring.self_target if factory?(call) || @meta_bodies.key?(scope.body)

            at_frame(index - 1) { yielded_target(call) }
          end

          # What `tap` / `then` yield (their receiver), and what `each` / `map` yield over an array literal.
          def yielded_target(call)
            return TOP unless call.is_a?(Prism::CallNode)

            receiver_node = call.receiver
            if RECEIVER_YIELDERS.include?(call.name) && receiver_node then receiver(receiver_node).first
            elsif ELEMENT_YIELDERS.include?(call.name) && receiver_node.is_a?(Prism::ArrayNode)
              constant_union(receiver_node.elements)
            else TOP
            end
          end

          def constant_union(elements)
            lists = elements.map { |element| constant?(element) ? constant_candidates(element) : nil }
            lists.empty? || lists.any?(&:nil?) ? TOP : [:const, lists.flatten.uniq]
          end

          # A mixin hook's first required parameter, written nowhere else: what mixes the hook's owner in, or a
          # subclass of it for `inherited`. Any other method parameter is no bound.
          def hook_parameter_target(declaring, name)
            scope = declaring.node
            return TOP unless scope.is_a?(Prism::DefNode)
            unless Scope::DiscoveryIndex::MIXIN_HOOK_NAMES.include?(scope.name) && first_required(scope) == name
              return TOP
            end
            return TOP unless writes(scope, name).size == 1 && !rebinder?(scope)

            owner = declaring.extra
            return TOP if owner == TOP

            scope.name == :inherited ? [:sub, owner] : [:mixers, owner, scope.name.to_s]
          end

          # Every write a plain assignment, and no call in the scope that rebinds a local without spelling a write.
          # Each value goes through {#receiver}; constants union their candidates; any other mix is no bound.
          def write_set_target(scope, name)
            found = writes(scope, name)
            return TOP if found.empty? || rebinder?(scope)

            targets = found.map do |write, nested|
              next TOP unless write.is_a?(Prism::LocalVariableWriteNode)

              value = write.value
              # A write in a nested block may see another `self`; only a constant reads the same there.
              if nested then constant?(value) ? constant_target(value) : TOP
              else receiver(value).first
              end
            end.uniq
            return targets.first if targets.size == 1
            return TOP unless targets.all? { |target| target in [:const, *] }

            [:const, targets.flat_map { |target| target[1] }.uniq]
          end

          # `[[write node, nested in a block?]]` of `name` in `scope`, not reading into a nested `def` / `class`. One
          # walk per scope indexes every name, so resolving the locals of a scope stays linear in its size.
          def writes(scope, name)
            return [] unless scope.is_a?(Prism::Node)

            key = [:writes, scope.node_id]
            index = @memo[key] ||= index_writes(scope)
            index.fetch(name, [])
          end

          def index_writes(scope, node = scope, index = {}, nested: false)
            return index if !node.equal?(scope) && SCOPE_GATES.any? { |gate| node.is_a?(gate) }

            (index[node.name] ||= []) << [node, nested] if LOCAL_WRITES.any? { |kind| node.is_a?(kind) }
            inner = nested || (!node.equal?(scope) && CLOSURES.any? { |kind| node.is_a?(kind) })
            node.compact_child_nodes.each { |child| index_writes(scope, child, index, nested: inner) }
            index
          end

          # The literal names a local holds when a reflective call's name is that local: every write a plain
          # assignment of a Symbol or String, and no rebinder in its scope. Nil otherwise.
          def local_literal_names(node)
            return nil unless node.is_a?(Prism::LocalVariableReadNode)

            index = @frames.size - 1 - node.depth
            return nil if index.negative?

            scope = @frames[index].node
            return nil if parameter_names(scope).include?(node.name) || rebinder?(scope)

            literal_writes(scope, node.name)
          end

          def literal_writes(scope, name)
            found = writes(scope, name)
            return nil if found.empty?

            names = found.map do |write, _|
              value = write.value if write.is_a?(Prism::LocalVariableWriteNode)
              case value
              when Prism::SymbolNode, Prism::StringNode then Source::SymbolName.of(value.unescaped)
              end
            end
            names.all? ? names.uniq : nil
          end

          # Whether `scope` holds a call that can rebind a local without spelling a write, nested blocks included.
          def rebinder?(scope)
            return true unless scope.is_a?(Prism::Node)

            key = [:rebinder, scope.node_id]
            return @memo[key] if @memo.key?(key)

            @memo[key] = rebinder_in?(scope, scope)
          end

          def rebinder_in?(scope, node)
            return true unless node.is_a?(Prism::Node)
            return false if !node.equal?(scope) && SCOPE_GATES.any? { |gate| node.is_a?(gate) }
            return true if node.is_a?(Prism::CallNode) && rebinder_call?(scope, node)

            node.compact_child_nodes.any? { |child| rebinder_in?(scope, child) }
          end

          # `binding`; an `eval`, a string `*_eval` or `local_variable_set` with arguments; a reflective call whose
          # name is one of those, or whose name no literal fixes, unless it is a local whose every write is a literal
          # that names none.
          def rebinder_call?(scope, node)
            return true unless node.is_a?(Prism::CallNode)
            return true if node.name == :binding || (REBINDERS.include?(node.name) && node.arguments)

            invocation = Source::ReflectiveCall.invocation(node) || Source::ReflectiveCall.block_pass(node)
            return false if invocation.nil?

            name = invocation.method_name
            return REBINDERS.include?(name) if name

            name_node = invocation.name_node
            names = literal_writes(scope, name_node.name) if name_node.is_a?(Prism::LocalVariableReadNode)
            names.nil? || names.any? { |literal| REBINDERS.include?(literal) }
          end
        end
      end
    end
  end
end
