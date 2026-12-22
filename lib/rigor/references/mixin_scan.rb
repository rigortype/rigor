# frozen_string_literal: true

require "prism"
require_relative "../analysis/parse_error_filter"

require_relative "../source/constant_path"
require_relative "../source/reflective_call"
require_relative "corpus_census"

module Rigor
  module References
    # ADR-136 WD3 — the mixin calls the discovery tables cannot place, read from one Ruby file: an `include`,
    # `prepend` or `extend` whose receiver is neither a constant nor lexical `self`. The tables record a mixin call on
    # a constant (`C.include(M)`, `C.send(:prepend, M)`, `C.class_eval { include M }`) and on lexical `self` (a class or
    # module body); any other call can add the module to an object or a class no table names, so the module's includer
    # set is open ({ReverseAncestry#open?}).
    #
    # An argument that could be a module and is no constant (a splat, a local, a call) could be any module, whatever
    # the receiver: such a call opens every module's includer set. A literal that cannot be a module (a symbol, a
    # string, a number, a hash) opens nothing, since Ruby raises on it. `self` as the argument is lexical `self` only
    # where the receiver is.
    #
    # The scan is syntax only. A mixin reached through a name no literal fixes (`send(name, M)`) counts as a mixin
    # call: a may-reading, so a wrong reading only opens more. One shape is read as no mixin call: a receiverless
    # `include(...)` whose value is another call's argument, `expect(x).to include(y)` (an RSpec matcher;
    # `Module#include` returns its receiver and is not written as an argument).
    #
    # The same parse reads the file's {CorpusCensus}: the constants it may rebind and the instance variables it may
    # write on another object.
    module MixinScan
      MIXERS = %i[include prepend extend].freeze

      # The blocks whose `self` is the constant receiver of their call, as the tables read them.
      CLASS_EVALS = %i[class_eval module_eval class_exec module_exec].freeze

      # The calls that join two matchers (`include(a).and include(b)`): a receiver of one is an argument still.
      MATCHER_JOINS = %i[and or & |].freeze

      # Arguments that cannot be a module.
      NOT_MODULES = [
        Prism::SymbolNode, Prism::InterpolatedSymbolNode, Prism::StringNode, Prism::InterpolatedStringNode,
        Prism::XStringNode, Prism::InterpolatedXStringNode, Prism::IntegerNode, Prism::FloatNode, Prism::RationalNode,
        Prism::ImaginaryNode, Prism::ArrayNode, Prism::HashNode, Prism::KeywordHashNode, Prism::NilNode,
        Prism::TrueNode, Prism::FalseNode, Prism::RegularExpressionNode, Prism::InterpolatedRegularExpressionNode,
        Prism::RangeNode, Prism::LambdaNode, Prism::BlockArgumentNode
      ].freeze

      # What one file opens: `opened`, the constant spellings (as written, `::` stripped) a mixin call off lexical
      # `self` names; `anywhere`, the byte offsets of the mixin calls with an argument that could be any module;
      # `census`, its {CorpusCensus::Facts}.
      Found = Data.define(:opened, :anywhere, :census) do
        def initialize(census: CorpusCensus::NOTHING, **) = super
      end
      NOTHING = Found.new(opened: [].freeze, anywhere: [].freeze)
      # The census of a file that does not parse: it may rebind any constant and write any ivar.
      UNPARSED_CENSUS = CorpusCensus::Facts.new(constants: [].freeze, loose: [].freeze, constants_anywhere: true,
                                                ivars: [].freeze, ivars_anywhere: true)

      # A byte test no file that mixes in can fail.
      PREFILTER = /(?<![A-Za-z0-9_])(?:include|prepend|extend)(?![A-Za-z0-9_])/n

      Walk = Struct.new(:frames, :opened, :anywhere)
      private_constant :Walk

      module_function

      # @param bytes — one Ruby file's bytes.
      def scan(bytes, ruby_version: nil)
        mixes = PREFILTER.match?(bytes.b)
        writes = CorpusCensus.prefilter?(bytes.b)
        return NOTHING unless mixes || writes

        options = ruby_version ? { version: ruby_version } : {}
        result = Prism.parse(bytes, **options)
        # A file that does not parse cannot be read for its mixin calls or its writes: it may hold any of them.
        unless Analysis::ParseErrorFilter.clean?(result, ruby_version)
          return Found.new(opened: [].freeze, anywhere: mixes ? [0].freeze : [].freeze,
                           census: writes ? UNPARSED_CENSUS : CorpusCensus::NOTHING)
        end

        census = writes ? CorpusCensus.scan(result.value) : CorpusCensus::NOTHING
        return Found.new(opened: [].freeze, anywhere: [].freeze, census: census) unless mixes

        walk = Walk.new([:program], [], [])
        visit(result.value, walk, false)
        Found.new(opened: walk.opened.uniq.freeze, anywhere: walk.anywhere.freeze, census: census)
      end

      # Whether `spelling` (as {Found#opened} spells it) can name the module `name`: the spelling is the name, or its
      # trailing segments. A spelling read inside `module A` can be `A::M` or a top-level `M`, so every module whose
      # name ends in the spelling is matched.
      def names?(spelling, name) = name == spelling || name.end_with?("::#{spelling}")

      class << self
        private

        # `walk.frames` is the lexical context, innermost last: `:program`, `:body` (a class, module or `class << self`
        # body), `:class_eval` (a block whose `self` is its call's constant receiver) or `:opaque` (a `def`, a lambda,
        # any other block, a `class << expr` body). `argument` says the node's value is another call's argument.
        def visit(node, walk, argument)
          return visit_call(node, walk, argument) if node.is_a?(Prism::CallNode)

          frame = frame_of(node)
          walk.frames.push(frame) if frame
          node.compact_child_nodes.each { |child| visit(child, walk, false) }
        ensure
          walk.frames.pop if frame
        end

        # A call's own block runs under the frame its call gives it; its receiver and arguments under the caller's.
        def visit_call(call, walk, argument)
          mixin_call(call, walk, argument)
          call.compact_child_nodes.each do |child|
            if child.equal?(call.block) && child.is_a?(Prism::BlockNode)
              visit_block(call, child, walk)
            elsif (arguments = call.arguments) && child.equal?(arguments)
              arguments.arguments.each { |value| visit(value, walk, true) }
            else
              visit(child, walk, argument && child.equal?(call.receiver) && MATCHER_JOINS.include?(call.name))
            end
          end
        end

        def visit_block(call, block, walk)
          walk.frames.push(constant?(call.receiver) && CLASS_EVALS.include?(call.name) ? :class_eval : :opaque)
          block.compact_child_nodes.each { |child| visit(child, walk, false) }
        ensure
          walk.frames.pop
        end

        def frame_of(node)
          case node
          when Prism::ClassNode, Prism::ModuleNode then :body
          when Prism::SingletonClassNode then node.expression.is_a?(Prism::SelfNode) ? :body : :opaque
          when Prism::DefNode, Prism::LambdaNode, Prism::BlockNode then :opaque
          end
        end

        def mixin_call(call, walk, argument)
          receiver, arguments = mixin_operands(call)
          return if arguments.nil?
          return if argument && receiver.nil? && MIXERS.include?(call.name)

          lexical = %i[body class_eval].include?(walk.frames.last) && (receiver.nil? || receiver.is_a?(Prism::SelfNode))
          closed = lexical || constant?(receiver)
          arguments.each { |value| mixin_argument(call, value, lexical, closed, walk) }
        end

        def mixin_argument(call, value, lexical, closed, walk)
          return if NOT_MODULES.any? { |kind| value.is_a?(kind) }
          return if lexical && value.is_a?(Prism::SelfNode)

          spelled = Source::ConstantPath.qualified_name_or_nil(value) if constant?(value)
          if spelled.nil?
            walk.anywhere << call.location.start_offset
          elsif !closed
            walk.opened << spelled.delete_prefix("::")
          end
        end

        # `[receiver, arguments]` of a mixin call, the receiver nil for an implicit one; nil for any other call. A
        # reflective spelling (`x.send(:include, M)`, `send(name, M)`) answers the receiver its sender sends to, and
        # a hidden receiver or argument list (a splat) answers one argument that could be any module.
        def mixin_operands(call)
          return [call.receiver, call.arguments&.arguments || []] if MIXERS.include?(call.name)

          inv = Source::ReflectiveCall.invocation(call)
          return nil unless inv && MIXERS.any? { |name| Source::ReflectiveCall.may_name?(inv, name) }

          arguments = Source::ReflectiveCall.argument_nodes(inv)
          self_node = inv.self_node
          return [call, [call]] if arguments.nil? || self_node.nil? || self_node == :yielded

          [self_node == :implicit ? nil : self_node, arguments]
        end

        def constant?(node) = node.is_a?(Prism::ConstantReadNode) || node.is_a?(Prism::ConstantPathNode)
      end
    end
  end
end
