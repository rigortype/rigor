# frozen_string_literal: true

require "prism"

module Rigor
  module Inference
    module ScopeIndexer
      module MixinInstalls
        # Issue #3581 (#3732 fix round 3) — the allowlist walk of a mixin hook's body, an eval block on its parameter,
        # or a string eval's source: what each puts on the class the module is mixed into ({MixinInstalls::Reading}).
        # Only the forms below are read; any other use of that class sets `every`.
        #
        # - On the class (the hook's parameter; `self` or no receiver in an eval block on it, or in a string eval's
        #   source): a literal definer ({DEFINERS}), a mixin of constants ({MIXINS}), an eval with a block
        #   ({EVALS}, read with `self` that class), a call that puts no name ({NEUTRAL}, or {KERNEL} with no
        #   receiver), and a `def` or `alias`.
        # - Anything else: walked for a use of the class. A `def` body is never entered (it sees no local of the hook,
        #   and its calls run later on an instance), nor is a nested `class` or `module` body.
        # - In a hook body, a call that rewrites the module's own `self` ({SELF_REWRITES}) sets `every`: the module
        #   then answers the name on the class.
        module Scan
          module_function

          DEFINERS = %i[define_method attr_reader attr_writer attr_accessor attr alias_method].freeze
          MIXINS = %i[include prepend extend].freeze
          EVALS = %i[class_eval module_eval class_exec module_exec instance_eval instance_exec].freeze
          # Calls on the class that put no name on it: queries, visibility, and its instance variables.
          NEUTRAL = %i[
            private public protected module_function private_class_method public_class_method private_constant
            public_constant name to_s inspect respond_to? method_defined? public_method_defined?
            private_method_defined? protected_method_defined? instance_methods ancestors include? is_a? kind_of?
            instance_of? < <= > >= == != equal? superclass const_defined? singleton_class? class hash
            instance_variable_get instance_variable_set instance_variable_defined? instance_variables instance_method
            constants const_get frozen? nil?
          ].freeze
          # Receiverless calls that answer from `Kernel` and touch no method table.
          KERNEL = %i[raise fail require require_relative puts warn lambda proc].freeze
          SELF_REWRITES = (DEFINERS + MIXINS + EVALS + %i[define_singleton_method remove_method undef_method]).freeze
          WRITES = [Prism::LocalVariableWriteNode, Prism::LocalVariableOperatorWriteNode,
                    Prism::LocalVariableOrWriteNode, Prism::LocalVariableAndWriteNode,
                    Prism::LocalVariableTargetNode].freeze
          private_constant :MIXINS, :EVALS, :NEUTRAL, :KERNEL, :SELF_REWRITES

          # Reads `node` into `reading` under `context` ({MixinInstalls::Context}).
          def scan(node, context, reading)
            return if node.nil? || node.is_a?(Prism::ClassNode) || node.is_a?(Prism::ModuleNode)
            return scan_call(node, context, reading) if node.is_a?(Prism::CallNode)
            return scan_def(node, context, reading) if node.is_a?(Prism::DefNode)

            reading.every = true if unread_use?(node, context)
            return scan_alias(node, context, reading) if node.is_a?(Prism::AliasMethodNode)
            return if node.is_a?(Prism::SingletonClassNode)

            node.compact_child_nodes.each { |child| scan(child, context, reading) }
          end

          # A use of the class this walk does not read: a read of the parameter, `self` where it is the
          # class, or a `class <<` on that class.
          def unread_use?(node, context)
            case node
            when Prism::SingletonClassNode then base?(node.expression, context)
            when Prism::LocalVariableReadNode then context.params.include?(node.name)
            when Prism::SelfNode then context.self_base
            else false
            end
          end

          def scan_def(node, context, reading)
            receiver = node.receiver
            MixinInstalls.add(reading, node.name) if receiver.nil? ? context.self_base : base?(receiver, context)
          end

          def scan_alias(node, context, reading)
            return unless context.self_base

            name = MixinInstalls.literal(node.new_name)
            name ? MixinInstalls.add(reading, name) : reading.every = true
          end

          def scan_call(node, context, reading)
            name, arguments, target = MixinInstalls.spelled(node)
            return base_call(node, name, arguments, target, context, reading) if on_base?(target, context)
            return reading.every = true if rewrites_self?(name, target, context)

            scan_other(node, context, reading)
          end

          def on_base?(target, context)
            base?(target, context) || (context.self_base && (target.nil? || target == :implicit))
          end

          def base_call(node, name, arguments, target, context, reading)
            return reading.every = true if name.nil?

            if DEFINERS.include?(name)
              names = definer_names(name, arguments)
              names ? names.each { |each| MixinInstalls.add(reading, each) } : reading.every = true
            elsif MIXINS.include?(name) then scan_mixins(arguments, context, reading)
            elsif EVALS.include?(name) then scan_eval(node, arguments, context, reading)
            elsif NEUTRAL.include?(name) || (target.nil? && KERNEL.include?(name))
              scan_other(node, context, reading, receiver: false)
            else reading.every = true
            end
          end

          # A hook body's call that rewrites the module's own method table or ancestry (`define_method(:x) { }` with
          # the module as `self`).
          def rewrites_self?(name, target, context)
            !context.self_base && MixinInstalls.self_target?(target) && (name.nil? || SELF_REWRITES.include?(name))
          end

          # The parts of a call, each walked for a use of the class: its receiver unless it is that class.
          def scan_other(node, context, reading, receiver: true)
            scan(node.receiver, context, reading) if receiver
            node.arguments&.arguments&.each { |argument| scan(argument, context, reading) }
            scan(node.block, context, reading)
          end

          def scan_mixins(arguments, context, reading)
            return reading.every = true if arguments.empty?

            arguments.each do |argument|
              names = ScopeIndexer.constant_receiver_candidates(argument, context.prefix)
              next reading.every = true if names.empty?

              reading.mixins.concat(names)
            end
          end

          # An eval on the class: its block runs with `self` that class; a string or a block argument is not read.
          def scan_eval(node, arguments, context, reading)
            block = node.block
            return reading.every = true unless block.is_a?(Prism::BlockNode)

            arguments.each { |argument| scan(argument, context, reading) }
            scan(block.body, context.with(self_base: true), reading)
          end

          def base?(node, context)
            (node.is_a?(Prism::LocalVariableReadNode) && context.params.include?(node.name)) ||
              (context.self_base && node.is_a?(Prism::SelfNode))
          end

          # The literal names a definer call spells, or nil when one is computed.
          def definer_names(name, arguments)
            names = definer_arguments(name, arguments).map { |argument| MixinInstalls.literal(argument) }
            return nil if names.empty? || names.any?(&:nil?)

            names.flat_map { |each| writer_names(name, each) }
          end

          # The arguments of a definer call that name what it defines.
          def definer_arguments(name, arguments)
            %i[alias_method define_method].include?(name) ? arguments.first(1) : arguments
          end

          def writer_names(name, each)
            case name
            when :attr_writer then ["#{each}="]
            when :attr_accessor then [each, "#{each}="]
            else [each]
            end
          end

          def definer?(name) = DEFINERS.include?(name)

          private_class_method :unread_use?, :scan_def, :scan_alias, :scan_call, :on_base?, :base_call,
                               :rewrites_self?, :scan_other, :scan_mixins, :scan_eval, :base?
        end
      end
    end
  end
end
