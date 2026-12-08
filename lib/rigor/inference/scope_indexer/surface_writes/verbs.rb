# frozen_string_literal: true

require "prism"

require_relative "../../../scope/surface_write"
require_relative "../../../source/reflective_call"

module Rigor
  module Inference
    module ScopeIndexer
      module SurfaceWrites
        # The verbs {SurfaceWrites::Walk} files a row at (ADR-137 WD1), and the row each files. The verb sets are
        # {Source::ReflectiveCall::Spellings}' roles, and a reflective spelling (`send`, `public_send`, `__send__`,
        # `method(:m).call`, `bind_call`) is unwrapped through {Source::ReflectiveCall} first, so no spelling of one is
        # written here (ADR-132's ratchet).
        module Verbs
          MIXERS = Source::ReflectiveCall::Spellings::MIXERS
          DEFINERS = Source::ReflectiveCall::Spellings::DEFINERS
          SINGLETON_DEFINERS = Source::ReflectiveCall::Spellings::SINGLETON_DEFINERS
          ALIASERS = Source::ReflectiveCall::Spellings::ALIASERS
          REMOVERS = Source::ReflectiveCall::Spellings::REMOVERS
          ATTRIBUTE_DEFINERS = Source::ReflectiveCall::Spellings::ATTRIBUTE_DEFINERS
          ATTRIBUTE_WRITERS = Source::ReflectiveCall::Spellings::ATTRIBUTE_WRITERS
          VISIBILITY_SETTERS = Source::ReflectiveCall::Spellings::VISIBILITY_SETTERS
          CLASS_VISIBILITY_SETTERS = Source::ReflectiveCall::Spellings::CLASS_VISIBILITY_SETTERS
          BLOCK_EVALUATORS = Source::ReflectiveCall::Spellings::BLOCK_EVALUATORS
          INSTANCE_EVALUATORS = Source::ReflectiveCall::Spellings::INSTANCE_EVALUATORS
          # The string forms that write a table: `eval` itself writes only its lexical cref (assumption NE).
          STRING_EVALUATORS = (Source::ReflectiveCall::Spellings::STRING_EVALUATORS - Set[:eval]).freeze
          # The verbs whose first argument alone names the method they write.
          FIRST_NAME_ONLY = (DEFINERS | SINGLETON_DEFINERS | ALIASERS).freeze
          # The verbs a visibility call's argument may itself be, whose names it then changes.
          NAMING_CALLS = (DEFINERS | ALIASERS | ATTRIBUTE_DEFINERS).freeze
          TABLE_VERBS = (DEFINERS | ALIASERS | REMOVERS | ATTRIBUTE_DEFINERS).freeze
          # The visibility verbs that write the receiver's singleton side.
          SINGLETON_VISIBILITY = (CLASS_VISIBILITY_SETTERS | Set[:module_function]).freeze
          # A receiverless block in a module whose `self` is what mixes the module in.
          HOOK_BLOCKS = Set[:included, :prepended].freeze

          private

          # `[name, self_node]` of a call, its reflective spelling unwrapped: `self_node` is a node, `:implicit`, or
          # nil where a splat hides it.
          def effective_call(call)
            return [nil, nil] unless call.is_a?(Prism::CallNode)

            invocation = Source::ReflectiveCall.invocation(call)
            return [call.name, call.receiver || :implicit] unless invocation&.method_name

            self_node = invocation.self_node
            [invocation.method_name, self_node.equal?(:yielded) ? nil : self_node]
          end

          def file_call(node)
            return unless node.is_a?(Prism::CallNode)
            return file_factory_block_pass(node) if factory?(node) && node.block.is_a?(Prism::BlockArgumentNode)

            invocation = Source::ReflectiveCall.invocation(node)
            unless invocation
              arguments = node.arguments&.arguments || []
              return file_verb(node, node.name, node.receiver || :implicit, arguments, node.block)
            end

            self_node = invocation.self_node
            self_node = nil if self_node.equal?(:yielded)
            arguments = Source::ReflectiveCall.argument_nodes(invocation)
            names = invocation.method_name ? [invocation.method_name] : local_literal_names(invocation.name_node)
            # A name no literal and no local's literal write set fixes files nothing (assumption NV).
            names&.each { |name| file_verb(node, name, self_node, arguments, invocation.block_node) }
          end

          # `arguments` is nil where a splat hides them.
          def file_verb(node, verb, self_node, arguments, block)
            if MIXERS.include?(verb) then file_mixin(node, verb, self_node, arguments)
            elsif TABLE_VERBS.include?(verb) then file_table_verb(node, verb, self_node, arguments)
            elsif SINGLETON_DEFINERS.include?(verb) then file_singleton_definer(node, verb, self_node, arguments)
            elsif VISIBILITY_SETTERS.include?(verb) || CLASS_VISIBILITY_SETTERS.include?(verb)
              file_visibility(node, verb, self_node, arguments)
            elsif BLOCK_EVALUATORS.include?(verb) && block.is_a?(Prism::BlockArgumentNode)
              file_evaluated_block_pass(node, verb, self_node)
            elsif STRING_EVALUATORS.include?(verb) && !block.is_a?(Prism::BlockNode)
              file_string_eval(node, verb, self_node, arguments)
            end
          end

          def file_mixin(node, verb, self_node, arguments)
            return if arguments && arguments.empty?

            target, side = verb == :extend ? singleton_receiver_of(self_node) : receiver_of(self_node)
            return if arguments&.all? { |argument| not_a_module?(argument, target) }

            side = :singleton if verb == :extend
            kind = if side == :singleton && inst_or_top?(target) then :object_singleton
                   elsif verb == :extend then :include
                   else verb
                   end
            note(node, verb, side, kind, target, closure_payload(arguments))
          end

          def file_table_verb(node, verb, self_node, arguments)
            return if arguments && arguments.empty?

            target, side = receiver_of(self_node)
            explicit = !(self_node.equal?(:implicit) || self_node.is_a?(Prism::SelfNode))
            return if verb == :attr && explicit && inst_or_top?(target) # `node.attr("x")` in HTML libraries

            note(node, verb, side, :table, target, names_payload(verb, arguments))
          end

          def file_singleton_definer(node, verb, self_node, arguments)
            return if arguments && arguments.empty?

            target, = singleton_receiver_of(self_node)
            kind = inst_or_top?(target) ? :object_singleton : :table
            note(node, verb, :singleton, kind, target, names_payload(verb, arguments))
          end

          # A visibility verb with no argument is the default for later `def`s, which the tables hold: no row.
          def file_visibility(node, verb, self_node, arguments)
            return if arguments && arguments.empty?

            target, side = receiver_of(self_node)
            side = :singleton if SINGLETON_VISIBILITY.include?(verb)
            note(node, verb, side, :table, target, visibility_payload(arguments))
          end

          def file_string_eval(node, verb, self_node, arguments)
            return if arguments && arguments.empty?

            instance = INSTANCE_EVALUATORS.include?(verb)
            target, side = instance ? singleton_receiver_of(self_node) : receiver_of(self_node)
            side = :singleton if instance
            note(node, verb, side, :table, target, EVERY)
          end

          # `included do` / `prepended do` in a module: what mixes the module in; `class_methods do` in a module and
          # `refine X do`: a module made at the site. Nil for any other receiverless block.
          def receiverless_block_target(name)
            current = frame
            in_module = current.kind == :module
            if in_module && HOOK_BLOCKS.include?(name) then [:mixers, current.self_target, name.to_s]
            elsif (in_module && name == :class_methods) || name == :refine then Operands::FRESH
            end
          end

          # `recv.class_eval(&blk)`: the passed block's body is not at the site, so whatever it writes is `Every`.
          def file_evaluated_block_pass(node, verb, self_node)
            instance = INSTANCE_EVALUATORS.include?(verb)
            target, side = instance ? singleton_receiver_of(self_node) : receiver_of(self_node)
            side = :singleton if instance
            note(node, verb, side, :table, target, EVERY)
          end

          # `def recv.x`, and a `def` that runs when a method or a rebinding block does, or that a `class << expr` body
          # holds where no table names it ({#singleton_body_row?}). A `def` in a lexical class body is a statement the
          # tables hold.
          def file_def(node)
            return unless node.is_a?(Prism::DefNode)

            receiver = node.receiver
            names = [:names, [node.name]]
            if receiver && !(receiver.is_a?(Prism::SelfNode) && !dynamic_body?)
              target, = receiver_of(receiver)
              return note(node, "def", :singleton, definee_kind(target, :singleton), target, names)
            end
            return if receiver || !(dynamic_body? || singleton_body_row?)

            target, side = frame.definee
            note(node, "def", side, definee_kind(target, side), target, names)
          end

          # `alias` / `undef` where {#file_def} files a `def`, or with an interpolated name anywhere, on the definee.
          def file_alias_or_undef(node)
            return unless node.is_a?(Prism::AliasMethodNode) || node.is_a?(Prism::UndefNode)

            alias_node = node.is_a?(Prism::AliasMethodNode)
            written = alias_node ? [node.new_name, node.old_name] : node.names
            interpolated = written.any? { |name| !name.is_a?(Prism::SymbolNode) }
            named = alias_node ? [node.new_name] : written
            return unless interpolated || dynamic_body? || singleton_body_row?

            target, side = frame.definee
            payload = interpolated ? EVERY : names_of(named)
            note(node, alias_node ? "alias" : "undef", side, definee_kind(target, side), target, payload)
          end

          # A singleton-side write on an object (`main`, an instance, a receiver no bound reaches) lands on that
          # object's own singleton; on a module, in its table.
          def definee_kind(target, side) = side == :singleton && inst_or_top?(target) ? :object_singleton : :table

          # `K = Class.new(&blk)`: the passed block's body is not at the site, so whatever it writes is `Every`, on the
          # constant the write names, or on no bound when nothing names the class.
          def file_factory_block_pass(node)
            note(node, node.name, :instance, :table, @factory_passes.fetch(node, TOP), EVERY)
          end
        end
      end
    end
  end
end
