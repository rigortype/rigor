# frozen_string_literal: true

require "prism"

require_relative "../../scope/surface_write"
require_relative "../../source/reflective_call"
require_relative "../declaration_walk/context"
require_relative "surface_writes/locals"
require_relative "surface_writes/operands"
require_relative "surface_writes/verbs"

module Rigor
  module Inference
    module ScopeIndexer
      # ADR-137 WD1/WD2 (#3774 slice S1) — the per-file surface-write classifier: every site of one file that can
      # write a method table or an ancestor list, as {Scope::SurfaceWrite} rows. One walk per file. It is total and
      # fails closed: a receiver it does not recognise is `Top`, a name or a module it does not recognise is `Every`,
      # and a raise files the one {Scope::SurfaceWrite::UNCLASSIFIED} row instead of dropping the file's index.
      #
      # It takes the class prefix a `class` / `module` header, a `K = Class.new { }` write and an eval-family block
      # make from {DeclarationWalk::Context}, and keeps its own frame stack for what that walk does not carry: `def`,
      # blocks, lambdas and `class <<`. One frame per Prism scope node, so a local read's `depth` names the frame that
      # declares it. Each frame holds `self` (`self_target`, `self_side`) and the default definee (`[target, side]`),
      # on which a nested `def`, `alias` or `undef` lands.
      #
      # The rows have no reader yet (S2 adds the first); `rigor doctor` lists the unbounded ones.
      module SurfaceWrites
        # One frame of the walk's stack. A plain class rather than a `Struct`, so `Frame.new` reads as a `Frame`.
        class Frame
          attr_reader :node, :kind, :self_target, :self_side, :definee, :ctx, :extra

          def initialize(node, kind, self_target, self_side, definee, ctx, extra)
            @node = node
            @kind = kind
            @self_target = self_target
            @self_side = self_side
            @definee = definee
            @ctx = ctx
            @extra = extra
          end
        end

        # The frame kinds that end a "dynamic body": a `def` or `alias` directly in one is a statement the declaration
        # tables already hold.
        LEXICAL = %i[program class module sclass].freeze
        OBJECT = [:const, ["Object"].freeze].freeze
        TOP = Scope::SurfaceWrite::TOP
        EVERY = Scope::SurfaceWrite::EVERY
        private_constant :LEXICAL, :OBJECT

        module_function

        # The rows of one parsed file, in source order, deep-frozen.
        def rows(root, path)
          Walk.new(root, path).rows
        rescue StandardError, SystemStackError # a nesting deep enough to exhaust the stack fails closed too
          [Scope::SurfaceWrite::UNCLASSIFIED].freeze
        end

        # One file's walk.
        class Walk
          include Locals
          include Operands
          include Verbs

          def initialize(root, path)
            @root = root
            @rows = []
            @meta_bodies = {}.compare_by_identity
            @factory_passes = {}.compare_by_identity
            @memo = {}
            context = DeclarationWalk::Context.root(source_path: path)
            @frames = [Frame.new(root, :program, OBJECT, :instance, [OBJECT, :instance].freeze, context, nil)]
          end

          def rows
            visit(@root.statements)
            @rows.each_with_index.sort_by { |row, index| [row[0], index] }.map(&:first).freeze
          end

          private

          def frame = @frames.last

          def push(frame)
            @frames.push(frame)
            yield
            nil
          ensure
            @frames.pop
          end

          # Runs the block with the frames as they stood at `index` (inclusive): a write's value, the receiver of a
          # `tap`, read where they are evaluated rather than where the walk stands.
          def at_frame(index)
            saved = @frames
            @frames = @frames[0..index]
            yield
          ensure
            @frames = saved
          end

          def visit(node)
            case node
            when nil then nil
            when Prism::ClassNode, Prism::ModuleNode then visit_declaration(node)
            when Prism::SingletonClassNode then visit_singleton_class(node)
            when Prism::DefNode then visit_def(node)
            when Prism::CallNode then visit_call(node)
            when Prism::LambdaNode then visit_lambda(node)
            when Prism::SuperNode, Prism::ForwardingSuperNode then visit_super(node)
            when Prism::AliasMethodNode, Prism::UndefNode then visit_alias_or_undef(node)
            when Prism::ConstantWriteNode, Prism::ConstantPathWriteNode, Prism::ConstantOrWriteNode,
                 Prism::ConstantPathOrWriteNode
              visit_constant_write(node)
            else visit_children(node)
            end
            nil
          end

          def visit_children(node) = node.is_a?(Prism::Node) && node.compact_child_nodes.each { |child| visit(child) }

          def visit_declaration(node)
            return unless node.is_a?(Prism::ClassNode) || node.is_a?(Prism::ModuleNode)

            visit(node.constant_path) if node.constant_path.is_a?(Prism::ConstantPathNode)
            visit(node.superclass) if node.is_a?(Prism::ClassNode)
            ctx = frame.ctx
            context = ctx.declaration_body(node) || ctx.lost_header_body
            prefix = context.prefix
            target = context.singleton_cref || prefix.empty? ? TOP : [:const, [prefix.join("::")]]
            kind = node.is_a?(Prism::ClassNode) ? :class : :module
            push(Frame.new(node, kind, target, :instance, [target, :instance], context, nil)) { visit(node.body) }
          end

          def visit_singleton_class(node)
            return unless node.is_a?(Prism::SingletonClassNode)

            expression = node.expression
            visit(expression)
            target = expression.is_a?(Prism::SelfNode) ? frame.self_target : receiver(expression).first
            definee = [target, :singleton]
            context = frame.ctx.singleton_class_body
            push(Frame.new(node, :sclass, target, :singleton, definee, context, nil)) { visit(node.body) }
          end

          def visit_def(node)
            return unless node.is_a?(Prism::DefNode)

            file_def(node)
            visit(node.receiver)
            push(def_frame(node)) do
              visit(node.parameters)
              visit(node.body)
            end
          end

          # The frame of a `def` body: `self` is an instance of the definee, the definee or a subclass for a singleton
          # method, and no bound at the top level or under another receiver. `extra` is the owner a hook's parameter
          # is bounded by: the definee for a singleton-side hook, an instance of it for an instance-side one.
          def def_frame(node)
            enclosing = frame
            definee_target = enclosing.definee.first
            receiver = node.receiver
            singleton = receiver.is_a?(Prism::SelfNode) || (receiver.nil? && enclosing.self_side == :singleton)
            self_target = if (receiver.nil? && enclosing.kind == :program) || (receiver && !singleton) then TOP
                          elsif singleton then wrap(:sub, definee_target)
                          else wrap(:inst, definee_target)
                          end
            owner = singleton ? definee_target : wrap(:inst, definee_target)
            Frame.new(node, :def, self_target, :instance, enclosing.definee, enclosing.ctx, owner)
          end

          def visit_call(node)
            return unless node.is_a?(Prism::CallNode)

            file_call(node)
            visit(node.receiver)
            visit(node.arguments)
            block = node.block
            return visit(block) unless block.is_a?(Prism::BlockNode)

            push(block_frame(node, block)) do
              visit(block.parameters)
              visit(block.body)
            end
          end

          # A block passed to `super` runs wherever the overridden method yields or rebinds it: a frame of its own,
          # so a local's `depth` counts it, with no bound on `self`.
          def visit_super(node)
            visit(node.arguments) if node.is_a?(Prism::SuperNode)
            return unless node.is_a?(Prism::SuperNode) || node.is_a?(Prism::ForwardingSuperNode)

            block = node.block
            return visit(block) unless block.is_a?(Prism::BlockNode)

            push(rebinding(block, TOP, frame.ctx, nil)) do
              visit(block.parameters)
              visit(block.body)
            end
          end

          def visit_lambda(node)
            return unless node.is_a?(Prism::LambdaNode)

            current = frame
            push(Frame.new(node, :closure, current.self_target, current.self_side, current.definee, current.ctx,
                           nil)) do
              visit(node.parameters)
              visit(node.body)
            end
          end

          def visit_alias_or_undef(node)
            file_alias_or_undef(node)
            visit_children(node)
          end

          # `K = Class.new(S) { }`: the block's `self` is the class the write names. `K = Class.new(&blk)`: the class
          # its block-pass row lands on.
          def visit_constant_write(node)
            split = frame.ctx.meta_new_split(node)
            if split
              body_self = split[2]
              target = body_self.empty? ? TOP : [:const, [body_self.join("::")]]
              if split[1] then @meta_bodies[split[1]] = [target, body_self]
              else @factory_passes[DeclarationWalk::Rules.meta_new_block_call(node)] = target
              end
            end
            visit_children(node)
          end

          # The frame a block body runs in, by the call it is passed to.
          def block_frame(call, block) # rubocop:disable Metrics/AbcSize
            name, self_node = effective_call(call)
            current = frame
            meta = block.body && @meta_bodies[block.body]
            return rebinding(block, meta[0], current.ctx.meta_new_body(meta[1]), call) if meta
            return rebinding(block, factory_target(call), current.ctx.factory_body, call) if factory?(call)
            return evaluator_frame(block, call, name, self_node) if BLOCK_EVALUATORS.include?(name)
            if CLOSURE_CALLS.include?(name)
              return Frame.new(block, :closure, current.self_target, current.self_side, current.definee, current.ctx,
                               call)
            end

            target = receiverless_block_target(name) if self_node.equal?(:implicit)
            return rebinding(block, target, current.ctx, call) if target

            if DEFINERS.include?(name) || SINGLETON_DEFINERS.include?(name)
              return Frame.new(block, :rebind, definer_block_self(name, self_node), :instance, current.definee,
                               current.ctx, call)
            end

            rebinding(block, TOP, current.ctx, call)
          end

          # `self` in a method body a definer's block becomes. `define_method`'s runs on an instance of the module it
          # writes, the definee when receiverless and a constant receiver otherwise, or on the module itself or a
          # subclass when it writes a singleton side (`singleton_class.define_method`, a `class << self` body).
          # `define_singleton_method`'s runs on its receiver: `self` when receiverless or `self`, a constant receiver or
          # a subclass of it otherwise. Any other receiver, and `self` at the top level, is no bound.
          def definer_block_self(name, self_node)
            current = frame
            implicit = self_node.equal?(:implicit) || self_node.is_a?(Prism::SelfNode)
            if SINGLETON_DEFINERS.include?(name)
              return TOP if implicit && current.kind == :program
              return singleton_self(current.self_target) if implicit
            end
            target, side = self_node.equal?(:implicit) ? current.definee : receiver_of(self_node)
            return TOP unless self_node.equal?(:implicit) || (target in [:const, *])
            return singleton_self(target) if side == :singleton || SINGLETON_DEFINERS.include?(name)

            wrap(:inst, target)
          end

          def rebinding(block, target, context, call)
            Frame.new(block, :rebind, target, :instance, [target, :instance], context, call)
          end

          # `recv.class_eval { }` runs the block as the receiver's body; `recv.instance_eval { }` with `self` the
          # receiver and the receiver's singleton as the definee.
          def evaluator_frame(block, call, name, self_node)
            instance = INSTANCE_EVALUATORS.include?(name)
            target, side = instance ? singleton_receiver_of(self_node) : receiver_of(self_node)
            ctx = frame.ctx
            split = ctx.eval_split(call)
            context = ctx.eval_body(split ? split[2] : [])
            definee = instance ? [target, :singleton] : [target, side]
            Frame.new(block, :rebind, target, side, definee, context, call)
          end

          # Whether a `def`, `alias` or `undef` here runs when a method or a rebinding block does, rather than as a
          # statement of a lexical body.
          def dynamic_body?(frames = @frames)
            frames.reverse_each do |each|
              return false if LEXICAL.include?(each.kind)
              return true if %i[def rebind].include?(each.kind)
            end
            false
          end

          # A `class << expr` body whose `def`, `alias` and `undef` the tables do not hold: on an object, or opened
          # where a method or a rebinding block runs, so it runs each time they do.
          def singleton_body_row?
            current = frame
            current.kind == :sclass && (!(current.self_target in [:const, *]) || dynamic_body?(@frames[0...-1]))
          end

          def note(node, verb, side, kind, target, payload)
            @rows << Scope::SurfaceWrite.build(node, verb: verb, side: side, kind: kind, target: target,
                                                     payload: payload)
            nil
          end
        end
      end
    end
  end
end
