# frozen_string_literal: true

require "prism"

require_relative "../source/constant_path"

module Rigor
  module References
    # ADR-136 WD3 — what one Ruby file of the corpus may rebind, read for every file, the ones outside `paths:`
    # included, so that the references ledger does not stand on the fold's census alone:
    #
    # - **Constant writes** (`L = Loud`, `SomeGem::Helpers = Loud`, `Object.const_set(:L, Loud)`): the names they
    #   bind, each under the lexical namespaces of the write and as written. A write through a base no name reaches
    #   (`obj::L = Loud`) binds its last segment anywhere ({Facts#loose}); a `const_set` whose name is no literal binds
    #   anything ({Facts#constants_anywhere}).
    # - **Instance variables another object writes**: `instance_variable_set` with a literal name, and the writes in
    #   an `instance_eval` or `instance_exec` block ({Facts#ivars}). A name no literal fixes, or an `instance_eval` of a
    #   string, may write any ({Facts#ivars_anywhere}).
    #
    # Syntax only; a may-reading, so a wrong reading only rebinds more.
    module CorpusCensus
      Facts = Data.define(:constants, :loose, :constants_anywhere, :ivars, :ivars_anywhere)
      NOTHING = Facts.new(constants: [].freeze, loose: [].freeze, constants_anywhere: false, ivars: [].freeze,
                          ivars_anywhere: false)

      # A byte test no file that writes a constant or another object's ivar can fail.
      PREFILTER = %r{
        instance_variable_set|instance_eval|instance_exec|const_set|
        [A-Z][A-Za-z0-9_]*\s*(?:\|\||&&|[-+*/%|&^]|<<|>>|\*\*)?=(?![=~>])
      }nx

      CONSTANT_WRITES = [
        Prism::ConstantWriteNode, Prism::ConstantOrWriteNode, Prism::ConstantAndWriteNode,
        Prism::ConstantOperatorWriteNode
      ].freeze
      PATH_WRITES = [
        Prism::ConstantPathWriteNode, Prism::ConstantPathOrWriteNode, Prism::ConstantPathAndWriteNode,
        Prism::ConstantPathOperatorWriteNode
      ].freeze
      IVAR_WRITES = [
        Prism::InstanceVariableWriteNode, Prism::InstanceVariableOrWriteNode, Prism::InstanceVariableAndWriteNode,
        Prism::InstanceVariableOperatorWriteNode, Prism::InstanceVariableTargetNode
      ].freeze
      LITERAL_NAMES = [Prism::SymbolNode, Prism::StringNode].freeze

      Walk = Struct.new(:constants, :loose, :constants_anywhere, :ivars, :ivars_anywhere)
      private_constant :Walk

      module_function

      def prefilter?(bytes) = PREFILTER.match?(bytes)

      # @param root — one file's Prism tree.
      def scan(root)
        walk = Walk.new([], [], false, [], false)
        visit(root, [], walk)
        Facts.new(constants: walk.constants.uniq.freeze, loose: walk.loose.uniq.freeze,
                  constants_anywhere: walk.constants_anywhere, ivars: walk.ivars.uniq.freeze,
                  ivars_anywhere: walk.ivars_anywhere)
      end

      class << self
        private

        # `prefix` is the lexical namespaces, outermost first; nil stands for one no name reaches.
        def visit(node, prefix, walk)
          inner = prefix
          case node
          when Prism::ClassNode, Prism::ModuleNode then inner = prefix + [spelled(node.constant_path)]
          when *CONSTANT_WRITES then bind(prefix, node.name.to_s, walk)
          when *PATH_WRITES then bind_path(prefix, node.target, walk)
          when Prism::CallNode then call(node, prefix, walk)
          end
          node.compact_child_nodes.each { |child| visit(child, inner, walk) }
        end

        def call(node, prefix, walk)
          case node.name
          when :const_set then const_set(node, prefix, walk)
          when :instance_variable_set then ivar_set(node, walk)
          when :instance_eval, :instance_exec then ivar_eval(node, walk)
          end
        end

        def const_set(node, prefix, walk)
          name = literal(node.arguments&.arguments&.first)
          return walk.constants_anywhere = true if name.nil?

          receiver = node.receiver
          if receiver.nil? || receiver.is_a?(Prism::SelfNode)
            bind(prefix, name, walk)
          elsif (base = spelled(receiver))
            bind([], base == "Object" ? name : "#{base}::#{name}", walk)
          else
            walk.loose << name
          end
        end

        def ivar_set(node, walk)
          name = literal(node.arguments&.arguments&.first)
          name ? walk.ivars << name.to_sym : walk.ivars_anywhere = true
        end

        def ivar_eval(node, walk)
          walk.ivars_anywhere = true if node.name == :instance_eval && node.arguments
          block = node.block
          return unless block.is_a?(Prism::BlockNode)

          stack = [block]
          until stack.empty?
            current = stack.pop
            next if current.is_a?(Prism::DefNode)

            walk.ivars << current.name if IVAR_WRITES.any? { |kind| current.is_a?(kind) }
            stack.concat(current.compact_child_nodes)
          end
        end

        def bind(prefix, name, walk)
          walk.constants << name
          known = prefix.take_while { |segment| !segment.nil? }
          known.each_index { |count| walk.constants << [*known.first(count + 1), name].join("::") }
          walk.loose << name.split("::").last if known.size < prefix.size
        end

        def bind_path(prefix, target, walk)
          path = spelled(target)
          if path
            bind(target.parent.nil? ? [] : prefix, path, walk)
          else
            walk.loose << target.name.to_s
          end
        end

        def spelled(node)
          return nil unless node.is_a?(Prism::ConstantReadNode) || node.is_a?(Prism::ConstantPathNode)

          Source::ConstantPath.qualified_name_or_nil(node)&.delete_prefix("::")
        end

        def literal(node) = LITERAL_NAMES.any? { |kind| node.is_a?(kind) } ? node.unescaped : nil
      end
    end
  end
end
