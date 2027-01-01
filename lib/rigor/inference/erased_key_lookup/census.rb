# frozen_string_literal: true

require "prism"

require_relative "../../source/node_children"
require_relative "../../source/reflective_call"

module Rigor
  module Inference
    class ErasedKeyLookup
      # One walk of a file, for {ErasedKeyLookup}: the parent of each node, the frame that declares each local read, and
      # every mention of each variable, constant write, call, method definition, symbol and string.
      class Census
        FRAMES = [
          Prism::ProgramNode, Prism::DefNode, Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode,
          Prism::BlockNode, Prism::LambdaNode
        ].freeze
        # The part of a frame node that Ruby evaluates in the frame around it.
        OUTER_PARTS = {
          Prism::DefNode => :receiver, Prism::ClassNode => :superclass, Prism::SingletonClassNode => :expression
        }.freeze
        PARAMETERS = [
          Prism::RequiredParameterNode, Prism::OptionalParameterNode, Prism::RestParameterNode,
          Prism::RequiredKeywordParameterNode, Prism::OptionalKeywordParameterNode, Prism::KeywordRestParameterNode,
          Prism::BlockParameterNode, Prism::BlockLocalVariableNode
        ].freeze
        LOCAL_WRITES = [
          Prism::LocalVariableWriteNode, Prism::LocalVariableTargetNode, Prism::LocalVariableOrWriteNode,
          Prism::LocalVariableAndWriteNode, Prism::LocalVariableOperatorWriteNode
        ].freeze
        INSTANCE_WRITES = [
          Prism::InstanceVariableWriteNode, Prism::InstanceVariableTargetNode, Prism::InstanceVariableOrWriteNode,
          Prism::InstanceVariableAndWriteNode, Prism::InstanceVariableOperatorWriteNode
        ].freeze
        CONSTANT_WRITES = [
          Prism::ConstantWriteNode, Prism::ConstantTargetNode, Prism::ConstantOrWriteNode, Prism::ConstantAndWriteNode,
          Prism::ConstantOperatorWriteNode, Prism::ConstantPathTargetNode, Prism::ConstantPathWriteNode,
          Prism::ConstantPathOrWriteNode, Prism::ConstantPathAndWriteNode, Prism::ConstantPathOperatorWriteNode
        ].freeze
        BODIES = [Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode].freeze
        NAMES = [Prism::SymbolNode, Prism::StringNode].freeze
        # Calls that define a method, or hand calls on, by a name they are given.
        DEFINERS = %i[
          attr attr_reader attr_writer attr_accessor alias_method define_method delegate instance_delegate
          def_delegator def_delegators def_instance_delegator def_instance_delegators
        ].freeze
        private_constant :BODIES, :DEFINERS, :NAMES, :FRAMES, :OUTER_PARTS, :PARAMETERS, :LOCAL_WRITES,
                         :INSTANCE_WRITES, :CONSTANT_WRITES

        # Every mention of one variable in the frame (for an instance variable, the file) that holds it, in source
        # order. A parameter is a write.
        Mentions = Struct.new(:reads, :writes)

        def initialize(root)
          @root = root
          @parents = {}.compare_by_identity
          @frames = {}.compare_by_identity
          @jumps = {}.compare_by_identity
          @mentions = {}.compare_by_identity
          @calls = {}
          @constants = {}
          @definitions = {}
          @names = []
          @open = false
          @interpolates = false
          @reflects = false
          visit(root, [], nil)
          @open ||= symbolizes?
          @names = @names.join("\0")
        end

        def parent(node) = @parents[node]

        # The frame that declares the local `read` reads.
        def frame(read) = @frames[read]

        def mentions(read)
          mentions_of(read.instance_of?(Prism::InstanceVariableReadNode) ? @root : @frames[read], read.name)
        end

        # The calls named `name` (`pr.ops ||= []` calls `ops`), and the `super` of each method that is.
        def calls(name) = @calls.fetch(name, [])

        def constant_writes(name) = @constants.fetch(name, [])

        # Whether a `def` or an `attr_reader` defines a method `name`, a String.
        def defines?(name) = @definitions.key?(name)

        # Whether a call may reach a variable, a constant or a method by a name the syntax does not show.
        def reflects? = @reflects

        # Whether a `next` or a `break` leaves `block` with a value of its own.
        def jumps?(block) = @jumps.key?(block)

        # Whether a symbol or string has `name` in it, or may name it ({#open_name?}, {#symbolizes?}). The arguments of
        # `attr_reader` do not count. Bytes are compared, as a string of the file may have any encoding.
        def named?(name) = @open || @names.include?(name.b)

        private

        def visit(node, frames, method)
          record(node, frames)
          record_name(node, method)
          @open ||= open_name?(node, frames, method)
          inner = FRAMES.include?(node.class) ? [*frames, node] : frames
          inner_method = node.instance_of?(Prism::DefNode) ? node.name : method
          outer = node.public_send(OUTER_PARTS[node.class]) if OUTER_PARTS.key?(node.class)
          node.rigor_each_child do |child|
            @parents[child] = node
            child.equal?(outer) ? visit(child, frames, method) : visit(child, inner, inner_method)
          end
        end

        def record(node, frames)
          case node
          when *PARAMETERS then mentions_of(frames.last, node.name).writes << node
          when Prism::LocalVariableReadNode, *LOCAL_WRITES then record_mention(node, frames[-1 - node.depth])
          when Prism::InstanceVariableReadNode, *INSTANCE_WRITES then record_mention(node, @root)
          when Prism::NextNode, Prism::BreakNode then @jumps[frames.last] = true
          end
        end

        def record_name(node, method)
          @definitions[node.name.name] = true if node.instance_of?(Prism::DefNode)
          case node
          when Prism::CallNode
            @reflects ||= Source::ReflectiveCall.reaches_by_name?(node)
            (@calls[node.name] ||= []) << node
          when Prism::CallOrWriteNode, Prism::CallAndWriteNode, Prism::CallOperatorWriteNode
            (@calls[node.read_name] ||= []) << node
          when Prism::SuperNode, Prism::ForwardingSuperNode then (@calls[method] ||= []) << node
          when *CONSTANT_WRITES then (@constants[constant_name(node)] ||= []) << node
          when Prism::SymbolNode, Prism::StringNode then record_text(node)
          end
        end

        # Whether `node` may name anything: an interpolated symbol, an interpolated string in a class body, where a
        # macro may take it, `&` before a call, and a call of {DEFINERS} on more than literals.
        def open_name?(node, frames, method)
          case node
          when Prism::InterpolatedSymbolNode then true
          when Prism::InterpolatedStringNode
            @interpolates = true
            method.nil? && frames.any? { |frame| BODIES.include?(frame.class) }
          when Prism::BlockArgumentNode then node.expression.instance_of?(Prism::CallNode)
          when Prism::CallNode
            DEFINERS.include?(node.name) && !node.arguments&.arguments.to_a.all? { |arg| NAMES.include?(arg.class) }
          end
        end

        # Whether the file interpolates a string and makes a symbol of one, by a call or by `&:to_sym`.
        def symbolizes?
          @interpolates && %w[to_sym intern].any? { |name| @calls[name.to_sym] || @names.include?(name) }
        end

        # The target of `P::MAP = …` holds the name.
        def constant_name(node) = (node.respond_to?(:target) ? node.target : node).name

        def record_text(node)
          call = @parents[@parents[node]]
          reader = call.instance_of?(Prism::CallNode) && call.name == :attr_reader
          reader ? @definitions[node.unescaped] = true : @names << node.unescaped.b
        end

        def record_mention(node, holder)
          read = node.instance_of?(Prism::LocalVariableReadNode) || node.instance_of?(Prism::InstanceVariableReadNode)
          @frames[node] = holder
          found = mentions_of(holder, node.name)
          (read ? found.reads : found.writes) << node
        end

        def mentions_of(holder, name)
          names = (@mentions[holder] ||= {})
          names[name] ||= Mentions.new([], [])
        end
      end
    end
  end
end
