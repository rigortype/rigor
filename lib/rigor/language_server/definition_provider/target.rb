# frozen_string_literal: true

require "prism"

require_relative "../../source/node_children"
require_relative "../../source/constant_path"

module Rigor
  module LanguageServer
    class DefinitionProvider
      # #143 S3 (issue #3563) — what the cursor is on, for the syntactic lane: a constant reference, a `class` /
      # `module` header's name, a `def`'s name, or an implicit-self call written in a `def` and outside every
      # block. It reads the buffer's Prism tree alone and recognises no definer: which class a `def` belongs to
      # and what a constant names are the discovery tables' answers (`Reflection::DefinitionSites#def_key`,
      # `Reflection.resolve_constant_binding`).
      #
      # `origin` is the byte range `[start, finish]` of the name under the cursor.
      module Target
        # A constant reference: `name` as written without a leading `::`, `rooted` for one written with it, and
        # the lexical place it is read in ({Lexical}), nil where the tree does not say what `self` is there.
        Constant = Data.define(:name, :rooted, :lexical, :origin)
        # The name of a `class` / `module` header, or of a constant write: `range` is the declaring node's.
        Declaration = Data.define(:range, :header, :origin)
        # The name of a `def`: `range` is the `def`'s, `selection` its name's.
        DefName = Data.define(:range, :selection, :origin)
        # An implicit-self call in a `def` (`def_range`) with no block, lambda or class body between them.
        SelfCall = Data.define(:node, :def_range, :origin)

        # Where a constant is read: Ruby's `Module.nesting` there, innermost first, and whether `self` is an
        # instance of the innermost class (`:instance`) or the class object (`:singleton`).
        Lexical = Data.define(:nesting, :side) do
          # `scope` as a constant read here sees it: this `Module.nesting`, and `self` as the innermost class's
          # instance or class object. The same two facts the typer's scope carries at the read.
          def over(scope)
            placed = scope.with_lexical_nesting(nesting)
            owner, = nesting
            return placed if owner.nil?

            combinator = Type::Combinator
            placed.with_self_type(side == :instance ? combinator.nominal_of(owner) : combinator.singleton_of(owner))
          end
        end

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
          when Prism::CallNode then self_call(path, offset)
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

          Constant.new(name: name, rooted: Source::ConstantPath.rooted?(reference), lexical: lexical(path),
                       origin: name_range(reference))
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

        def self_call(path, offset)
          call = path.last
          return nil unless call.receiver.nil? && on?(call.message_loc, offset)

          frame = path[0...-1].rfind { |node| FRAMES.include?(node.class) }
          return nil unless frame.is_a?(Prism::DefNode)

          SelfCall.new(node: call, def_range: range_of(frame.location), origin: range_of(call.message_loc))
        end

        # The lexical place of the last node of `path`: each `class` / `module` whose body holds it pushes one
        # nesting entry, and the innermost `def`, `class << self` or class body says what `self` is. Nil where a
        # `class << expr` or a `def expr.name` on anything but `self` stands between: the tree does not name that
        # object's class.
        def lexical(path)
          nesting = []
          side = :singleton
          path.each_cons(2) do |node, inner|
            case node
            when Prism::ClassNode, Prism::ModuleNode
              next unless node.body.equal?(inner)

              nesting = Source::ConstantPath.pushed_nesting(nesting, node.constant_path)
              side = :singleton
            when Prism::SingletonClassNode, Prism::DefNode
              side = self_side(node, inner, side)
              return nil if side.nil?
            end
          end
          Lexical.new(nesting: nesting.freeze, side: side == :instance ? :instance : :singleton)
        end

        # `side` as a `class <<` or `def` holding `inner` leaves it: `:singleton_class` inside `class << self`,
        # whose `def`s run on the class object, and `:instance` inside any other receiverless `def`. Nil for a
        # receiver that is not `self`.
        def self_side(node, inner, side)
          unless node.is_a?(Prism::DefNode)
            return (node.body.equal?(inner) ? self_only(node.expression, :singleton_class) : side)
          end
          return side if node.receiver.equal?(inner)
          return self_only(node.receiver, side) if node.receiver

          side == :singleton_class ? side : :instance
        end

        def self_only(receiver, side) = receiver.is_a?(Prism::SelfNode) ? side : nil

        private_class_method :path_to, :on?, :range_of, :constant, :header?, :name_range, :constant_write,
                             :written_name, :def_name, :self_call, :lexical, :self_side, :self_only
      end
    end
  end
end
