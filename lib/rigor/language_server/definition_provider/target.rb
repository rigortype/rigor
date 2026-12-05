# frozen_string_literal: true

require "prism"

require_relative "../../source/node_children"
require_relative "../../source/constant_path"

module Rigor
  module LanguageServer
    class DefinitionProvider
      # #143 S3 (issue #3563) — what the cursor is on: for the syntactic lane a constant reference, a `class` /
      # `module` header's name, a `def`'s name, or an implicit-self call written in a `def` and outside every
      # block; for the typed lane (#143 S4, issue #3564) any other call's name. It reads the buffer's Prism tree
      # alone, recognises no definer and derives no declaration context: which class a `def` belongs to, what
      # `Module.nesting` is at a read and what a constant names are the discovery side's answers
      # (`Reflection::DefinitionSites#def_key` and `#lexical_place`, `Reflection::ConstantBinding.resolve`).
      #
      # `origin` is the byte range `[start, finish]` of the name under the cursor.
      module Target
        # A constant reference: `name` as written without a leading `::`, `rooted` for one written with it, and
        # `foreign_self` for a read below `class << expr` or `def expr.name` for any `expr` but `self`, where the
        # tree does not name the class `self` belongs to.
        # `singleton_scoped` is for a read inside a `class << self` body that itself declares a constant of the
        # reference's first segment: Ruby reads that one, and no name spells a singleton class's constant.
        Constant = Data.define(:name, :rooted, :foreign_self, :singleton_scoped, :origin)
        # The name of a `class` / `module` header, or of a constant write: `range` is the declaring node's.
        Declaration = Data.define(:range, :header, :origin)
        # The name of a `def`: `range` is the `def`'s, `selection` its name's.
        DefName = Data.define(:range, :selection, :origin)
        # An implicit-self call in a `def` (`def_range`) with no block, lambda or class body between them.
        SelfCall = Data.define(:node, :def_range, :origin)
        # Any other call, with the cursor on its name: one with a receiver (`x.greet`, `self.greet`, `x&.greet`,
        # `Foo.new`), or an implicit-self call with a block, a lambda or a class body between it and the nearest
        # `def`, or with no `def` around it. The typed lane's.
        Call = Data.define(:node, :origin)

        # The nodes that give a body its own `self`, or its own method definee.
        FRAMES = [Prism::DefNode, Prism::BlockNode, Prism::LambdaNode, Prism::ClassNode, Prism::ModuleNode,
                  Prism::SingletonClassNode].freeze
        CONSTANT_WRITES = [Prism::ConstantWriteNode, Prism::ConstantOrWriteNode, Prism::ConstantAndWriteNode,
                           Prism::ConstantOperatorWriteNode, Prism::ConstantTargetNode,
                           Prism::ConstantPathTargetNode].freeze
        PATH_WRITES = [Prism::ConstantPathWriteNode, Prism::ConstantPathOrWriteNode,
                       Prism::ConstantPathAndWriteNode, Prism::ConstantPathOperatorWriteNode].freeze
        private_constant :FRAMES, :CONSTANT_WRITES, :PATH_WRITES

        module_function

        # @return the target at byte `offset` of the tree under `root`, or nil.
        def at(root, offset)
          path = path_to(root, offset)
          leaf = path.last
          case leaf
          when Prism::ConstantReadNode then constant(path, offset)
          when Prism::ConstantPathNode then constant(path, offset) if on?(leaf.name_loc, offset)
          when Prism::DefNode then def_name(leaf) if on?(leaf.name_loc, offset)
          when Prism::CallNode then call(path, offset)
          when *CONSTANT_WRITES then constant_write(leaf, offset)
          end
        end

        # The nodes from `root` down to the innermost one holding `offset`. A cursor right after a node counts as
        # on it where no node starts there.
        def path_to(root, offset)
          path = []
          node = root
          while node
            path << node
            inside = nil
            after = nil
            node.rigor_each_child do |child|
              location = child.location
              inside ||= child if location.start_offset <= offset && offset < location.end_offset
              after ||= child if location.end_offset == offset
            end
            node = inside || after
          end
          path
        end

        def on?(location, offset)
          !location.nil? && location.start_offset <= offset && offset <= location.end_offset
        end

        def range_of(location) = [location.start_offset, location.end_offset].freeze

        def constant(path, offset)
          reference = path.last
          holder = path[-2]
          if header?(holder) && holder.constant_path.equal?(reference)
            return Declaration.new(range: range_of(holder.location), header: true, origin: name_range(reference))
          end
          return constant_write(holder, offset) if PATH_WRITES.include?(holder.class) && holder.target.equal?(reference)

          name = Source::ConstantPath.qualified_name_or_nil(reference)
          return nil if name.nil?

          rooted = Source::ConstantPath.rooted?(reference)
          Constant.new(name: name, rooted: rooted, foreign_self: foreign_self?(path),
                       singleton_scoped: !rooted && singleton_scoped?(path, name), origin: name_range(reference))
        end

        def header?(node) = node.is_a?(Prism::ClassNode) || node.is_a?(Prism::ModuleNode)

        def name_range(reference)
          range_of(reference.is_a?(Prism::ConstantPathNode) ? reference.name_loc : reference.location)
        end

        # The name a constant write assigns: a declaration when the write creates a class or module, which the
        # site reader decides.
        def constant_write(node, offset)
          name = written_name(node)
          return nil unless on?(name, offset)

          Declaration.new(range: range_of(node.location), header: false, origin: range_of(name))
        end

        def written_name(node)
          return node.target.name_loc if PATH_WRITES.include?(node.class)

          node.is_a?(Prism::ConstantTargetNode) ? node.location : node.name_loc
        end

        def def_name(node)
          selection = range_of(node.name_loc)
          DefName.new(range: range_of(node.location), selection: selection, origin: selection)
        end

        def call(path, offset)
          call = path.last
          return nil unless on?(call.message_loc, offset)

          origin = range_of(call.message_loc)
          frame = path[0...-1].rfind { |node| FRAMES.include?(node.class) }
          return Call.new(node: call, origin: origin) unless call.receiver.nil? && frame.is_a?(Prism::DefNode)

          SelfCall.new(node: call, def_range: range_of(frame.location), origin: origin)
        end

        # Whether a `class << expr` body or a `def expr.name` for an `expr` other than `self` holds the last node
        # of `path`.
        def foreign_self?(path)
          path.each_cons(2).any? do |node, inner|
            case node
            when Prism::SingletonClassNode then node.body.equal?(inner) && !node.expression.is_a?(Prism::SelfNode)
            when Prism::DefNode
              receiver = node.receiver
              !receiver.nil? && !receiver.equal?(inner) && !receiver.is_a?(Prism::SelfNode)
            end
          end
        end

        # Whether the last node of `path` sits in a `class << self` body while some `class << self` body of the
        # file declares, anywhere in it, a class, a module or a constant write whose name starts with the first
        # segment of `name`.
        def singleton_scoped?(path, name)
          return false unless path.each_cons(2).any? { |node, inner| singleton_body?(node) && node.body.equal?(inner) }

          head, = name.split("::", 2)
          singleton_declared(path.fetch(0), false).include?(head)
        end

        def singleton_body?(node) = node.is_a?(Prism::SingletonClassNode) && node.expression.is_a?(Prism::SelfNode)

        # The first segments of the constants declared below `node` inside a `class << self` body.
        def singleton_declared(node, inside)
          inside ||= singleton_body?(node)
          found = inside ? [declared_head(node)].compact : []
          node.rigor_each_child { |child| found.concat(singleton_declared(child, inside)) }
          found
        end

        # The first segment of the constant a node declares, or nil.
        def declared_head(node)
          declared = if header?(node) then Source::ConstantPath.qualified_name_or_nil(node.constant_path)
                     elsif PATH_WRITES.include?(node.class) then Source::ConstantPath.qualified_name_or_nil(node.target)
                     elsif CONSTANT_WRITES.include?(node.class) && node.respond_to?(:name) then node.name.to_s
                     end
          declared&.split("::", 2)&.fetch(0)
        end

        private_class_method :on?, :range_of, :constant, :header?, :name_range, :constant_write,
                             :written_name, :def_name, :call, :foreign_self?, :singleton_scoped?,
                             :singleton_body?, :singleton_declared, :declared_head
      end
    end
  end
end
