# frozen_string_literal: true

require "json"
require "prism"

require_relative "../type"
require_relative "unknown_store_widening"
require_relative "mutation_widening"
require_relative "construction_escape"

module Rigor
  module Inference
    # MEASUREMENT PROTOTYPE, issue #3557 (135-M1). Not for merging.
    #
    # An arm of ADR-135 S3's rule, behind `RIGOR_MUT_ARM`: M-A's `unclassified_only` trigger with the floor
    # {UnknownStoreWidening.callee_block_floor}, applied after the statement that holds the escaping use, and with
    # rowless receiver uses counted as escapes.
    #
    #   RIGOR_MUT_ARM=log    classify every hand-off of a content-carrying local and log it; floor nothing.
    #   RIGOR_MUT_ARM=proto  floor the local after each escaping hand-off.
    #   RIGOR_MUT_ROWS=a,b   callee keys read as argument rows (borrows): the third arm.
    #   RIGOR_MUT_LOG=path   JSON lines, one per classified hand-off.
    #
    # A hand-off is a bare local read as an argument (positional, keyword value, splat, block-pass) of a call, a
    # `yield` or a `super`, or as the receiver of a call. Its kind:
    #
    #   resolved        the call resolves to project definitions (today's callee census owns it): not floored.
    #   core_row        an argument of a core-class reader the signatures answer: a borrow.
    #   core_kept       an argument a core container keeps (`out << a`): escape.
    #   signature_only  an argument of a method only a signature answers (`JSON.generate(a)`, `puts a`): escape,
    #                   unless RIGOR_MUT_ROWS names the callee.
    #   unresolved      an argument of a call nothing answers, or whose receiver is untyped: escape.
    #   yield, super    escape.
    #   frame_access    `binding`, a string `eval`, `local_variable_get`: every carrier local of the frame escapes.
    #   receiver_rowless  the receiver of a call the carrier's core class does not answer, or that the project
    #                   defines on that class: escape.
    #
    # A use inside a block or lambda is classified where it runs and floors the outer binding after the enclosing
    # statement of every nesting level (the capture rule: a read-only borrow inside keeps the fact).
    module MutFloorPrototype # rubocop:disable Metrics/ModuleLength
      MODE = ENV.fetch("RIGOR_MUT_ARM", nil)
      LOG_PATH = ENV.fetch("RIGOR_MUT_LOG", nil)
      ROWS = begin
        raw = ENV.fetch("RIGOR_MUT_ROWS", "")
        raw = File.read(raw[1..]) if raw.start_with?("@")
        raw.split(/[,\n]/).map(&:strip).reject(&:empty?).to_set.freeze
      end

      ESCAPES = %i[
        core_kept signature_only unresolved yield super receiver_rowless receiver_voided frame_access
      ].to_set.freeze
      # The engine's own probes: a `dump_type(x)` or `assert_type(t, x)` is no use of `x`.
      PROBES = %i[dump_type assert_type].to_set.freeze
      CORE_CLASSES = %w[
        Array Hash String Symbol Integer Float Rational Complex Range NilClass TrueClass FalseClass Regexp Set
      ].to_set.freeze
      KEEPERS = {
        "Array" => %i[<< push append prepend unshift insert []= fill].to_set.freeze,
        "Hash" => %i[[]= store].to_set.freeze,
        "Set" => %i[<< add add?].to_set.freeze
      }.freeze
      NO_KEEPERS = Set.new.freeze
      # A nested statement list is scanned when it is evaluated; a class, module or def body is one.
      STOP_NODES = [Prism::StatementsNode].freeze
      FROZEN = :mut_frozen

      module_function

      def on? = !MODE.nil?
      def flooring? = MODE == "proto"

      def pending = (Thread.current[:rigor_mut_pending] ||= [])

      # WD11's per-value-expression frozen proof, as far as the prototype reads it: a String literal the parser marks
      # frozen, or `.freeze` on a literal.
      def frozen_value?(node)
        case node
        when Prism::StringNode then node.frozen?
        when Prism::CallNode
          node.name == :freeze && node.arguments.nil? &&
            [Prism::ArrayNode, Prism::HashNode, Prism::StringNode].any? { |k| node.receiver.is_a?(k) }
        else false
        end
      end

      def carrier?(type)
        UnknownStoreWidening.callee_floorable?(type) && UnknownStoreWidening.callee_block_floor(type) != type
      end

      # --- the call hook -------------------------------------------------------------------------------------------

      def after_call(evaluator, node, post_scope)
        return post_scope unless on?

        scope = evaluator.send(:scope)
        return post_scope if PROBES.include?(node.name) && node.receiver.nil?

        events = argument_events(evaluator, node, scope)
        receiver = receiver_event(node, scope)
        events << receiver if receiver
        events.concat(frame_events(node, post_scope)) if ConstructionEscape.frame_access?(node)
        events.reduce(post_scope) { |acc, event| apply(evaluator, node, acc, *event) }
      end

      # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
      def argument_locals(node)
        names = []
        args = node.respond_to?(:arguments) ? node.arguments : nil
        (args.respond_to?(:arguments) ? args.arguments : []).each do |arg|
          case arg
          when Prism::LocalVariableReadNode then names << arg.name
          when Prism::SplatNode
            names << arg.expression.name if arg.expression.is_a?(Prism::LocalVariableReadNode)
          when Prism::KeywordHashNode
            arg.elements.each do |pair|
              next unless pair.is_a?(Prism::AssocNode)

              value = pair.value.is_a?(Prism::ImplicitNode) ? pair.value.value : pair.value
              names << value.name if value.is_a?(Prism::LocalVariableReadNode)
            end
          end
        end
        block = node.respond_to?(:block) ? node.block : nil
        if block.is_a?(Prism::BlockArgumentNode) && block.expression.is_a?(Prism::LocalVariableReadNode)
          names << block.expression.name
        end
        names
      end

      def argument_events(evaluator, node, scope)
        names = argument_locals(node).select { |name| scope.locals.key?(name) && carrier?(scope.local(name)) }
        return [] if names.empty?

        kind, callee = classify_callee(evaluator, node, scope)
        names.uniq.map { |name| [name, kind, callee] }
      end

      def classify_callee(evaluator, node, scope)
        resolved = evaluator.send(:argument_mutating_callees, node)
        return [:resolved, callee_key(node, scope)] unless resolved.empty?

        loader = scope.environment.rbs_loader
        if node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode)
          known = loader&.instance_method(class_name: "Object", method_name: node.name)
          return known ? [:signature_only, "Kernel##{node.name}"] : [:unresolved, "self.#{node.name}"]
        end
        class_name, side = receiver_class(scope.type_of(node.receiver))
        return [:unresolved, "(untyped).#{node.name}"] if class_name.nil?

        key = "#{class_name}#{side == :singleton ? '.' : '#'}#{node.name}"
        known = if side == :singleton then loader&.singleton_method(class_name: class_name, method_name: node.name)
                else loader&.instance_method(class_name: class_name, method_name: node.name)
                end
        return [:unresolved, key] unless known
        return [:signature_only, key] unless side == :instance && CORE_CLASSES.include?(class_name)
        return [:receiver_voided, key] unless scope.user_def_for(class_name, node.name).nil?

        [KEEPERS.fetch(class_name, NO_KEEPERS).include?(node.name) ? :core_kept : :core_row, key]
      rescue StandardError => e
        [:unresolved, "(error #{e.class}).#{node.name}"]
      end
      # rubocop:enable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity

      def callee_key(node, scope)
        return "self.#{node.name}" if node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode)

        class_name, side = receiver_class(scope.type_of(node.receiver))
        return "(untyped).#{node.name}" if class_name.nil?

        "#{class_name}#{side == :singleton ? '.' : '#'}#{node.name}"
      rescue StandardError
        "(error).#{node.name}"
      end

      def receiver_class(type)
        case type
        when Type::Nominal then [type.class_name, :instance]
        when Type::Singleton then [type.class_name, :singleton]
        when Type::Tuple then ["Array", :instance]
        when Type::HashShape then ["Hash", :instance]
        when Type::Constant then [type.value.class.name, :instance]
        when Type::Difference, Type::Refined then receiver_class(type.base)
        else [nil, nil]
        end
      end

      def receiver_event(node, scope)
        receiver = node.receiver
        return nil unless receiver.is_a?(Prism::LocalVariableReadNode) && scope.locals.key?(receiver.name)

        type = scope.local(receiver.name)
        return nil unless carrier?(type)

        class_name = UnknownStoreWidening.carrier_class(type)
        return nil if class_name.nil?

        loader = scope.environment.rbs_loader
        return nil if loader.nil?

        known = loader.instance_method(class_name: class_name, method_name: node.name)
        voided = !scope.user_def_for(class_name, node.name).nil?
        return nil if known && !voided

        [receiver.name, :receiver_rowless, "#{class_name}##{node.name}"]
      rescue StandardError
        nil
      end

      # Frame access (ADR-135 WD2's frame event): every content-carrying local of the frame escapes.
      def frame_events(node, scope)
        scope.locals.filter_map { |name, type| [name, :frame_access, "frame.#{node.name}"] if carrier?(type) }
      end

      # --- the statement hook --------------------------------------------------------------------------------------

      # `current` with every local an escaping use inside `stmt` named rebound to its floor: the uses the call hook
      # recorded while `stmt` was evaluated (its own closures included), and `stmt`'s `yield` and `super` arguments.
      def after_statement(evaluator, stmt, current, mark)
        acc = current
        yield_super_nodes(stmt).each do |node|
          kind = node.is_a?(Prism::YieldNode) ? :yield : :super
          argument_locals(node).uniq.each do |name|
            next unless acc.locals.key?(name) && carrier?(acc.local(name))

            acc = apply(evaluator, node, acc, name, kind, kind.to_s)
          end
        end
        queue = pending
        index = mark
        while index < queue.size
          name, type, floored = queue[index]
          index += 1
          next unless acc.locals.key?(name)

          bound = acc.local(name)
          next unless bound == type || (bound.is_a?(Type::Union) && bound.members.include?(type))

          acc = acc.with_mutated_local(name, bound == type ? floored : UnknownStoreWidening.callee_block_floor(bound))
        end
        acc
      end

      def yield_super_nodes(stmt)
        found = []
        walk(stmt, found)
        found
      end

      def walk(node, found)
        found << node if node.is_a?(Prism::YieldNode) || node.is_a?(Prism::SuperNode)
        node.compact_child_nodes.each do |child|
          next if STOP_NODES.any? { |klass| child.is_a?(klass) }

          walk(child, found)
        end
      end

      # --- floor and log -------------------------------------------------------------------------------------------

      def apply(evaluator, node, scope, name, kind, callee)
        return scope unless scope.locals.key?(name)

        type = scope.local(name)
        return scope unless carrier?(type)

        frozen = scope.construction_fact?(name, FROZEN)
        row = ROWS.include?(callee)
        escapes = ESCAPES.include?(kind) && !row && !frozen
        log(evaluator, node, type, local: name, kind: kind, callee: callee, escapes: escapes, row: row, frozen: frozen)
        return scope unless flooring? && escapes

        floored = UnknownStoreWidening.callee_block_floor(type)
        pending << [name, type, floored]
        scope.with_mutated_local(name, floored)
      end

      def logged = (Thread.current[:rigor_mut_logged] ||= {})

      def log(evaluator, node, type, **fields)
        return if LOG_PATH.nil?

        path = evaluator.send(:scope).source_path
        key = [path, node.location.start_offset, fields[:local], fields[:kind]].hash
        return if logged[key]

        logged[key] = true
        location = node.location
        row = { path: path, line: location.start_line, end_line: location.end_line, offset: location.start_offset }
        row.merge!(fields, shape: shape_of(type), type: type.describe.to_s[0, 200])
        File.open(LOG_PATH, "a") { |io| io.puts(JSON.generate(row)) }
      end

      def shape_of(type)
        case type
        when Type::Tuple then { carrier: "tuple", size: type.elements.size }
        when Type::HashShape
          keys = type.pairs.keys.map { |k| k.is_a?(Symbol) ? ":#{k}" : k.inspect }
          { carrier: "hash_shape", keys: keys.first(8) }
        when Type::Constant then { carrier: "string" }
        when Type::Union then { carrier: "union", members: type.members.map { |m| shape_of(m)[:carrier] } }
        else { carrier: type.class.name.split("::").last.downcase }
        end
      end
    end
  end
end
