# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"

module Rigor
  module Effects
    # Types the operands the main pass evaluates past without typing (issue #4448, ADR-103 WD23): the value of a
    # `return`, the arguments of a `yield` or a `super`, an interpolation, the expression of a splat. Their value
    # decides nothing the typer answers, so it has no reason to type them, and a call there left no record.
    #
    # The evaluation files each such node with every scope it stood in ({Collector.defer}). {.type} runs once the file's
    # diagnostics exist, and only fills in records that are missing. The evaluation may meet a node in a scope it does
    # not run in: before a loop's body has moved its locals, or in a probe that skips a write. So an operand is typed in
    # each of its scopes, and a call whose receiver they do not agree on keeps no record.
    class DeferredOperands
      # The distinct scopes one node is typed in. A node met in more keeps no records.
      SCOPES = 8
      private_constant :SCOPES

      # @param accumulator — the file's {Collector::Accumulator}, whose missing records this fills in.
      def self.type(accumulator)
        new(accumulator).run
      end

      def initialize(accumulator)
        @accumulator = accumulator
        @queue = accumulator.take_deferred.to_a
        @scopes = {}.compare_by_identity
        @records = {}.compare_by_identity
        @withheld = Set.new.compare_by_identity
      end

      def run
        return if @queue.empty?

        Inference::ExpressionTyper.with_separate_return_memo do
          until @queue.empty?
            node, scopes = @queue.shift
            settle(node, scopes)
          end
        end
        @records.each { |node, record| @accumulator.record(node, record) unless @withheld.include?(node) }
      end

      private

      def settle(node, scopes)
        operands = operands(node)
        gaps = gaps(operands)
        return if gaps.empty?

        met = (@scopes[node] ||= [])
        fresh = scopes.reject { |scope| met.include?(scope) }
        met.concat(fresh)
        return @withheld.merge(gaps) if met.size > SCOPES

        fresh.each { |scope| @withheld.merge(gaps) unless typed?(operands, scope) }
      end

      # Types the operands one after the other, so that a later one sees what an earlier one assigned. Answers false
      # when the typing raised.
      def typed?(operands, scope)
        trial = Collector::Accumulator.new(@accumulator.path, filing: true)
        Collector.recording_into(trial) do
          quietly(scope.environment) { operands.reduce(scope) { |entry, operand| entry.evaluate(operand).last } }
        end
        trial.calls.each { |node, record| merge(node, record) }
        @queue.concat(trial.take_deferred.to_a)
        true
      rescue StandardError
        false
      rescue SystemStackError => e
        # One raised from C leaves no stack to recover on ({Collector.build}).
        raise if e.backtrace.nil?

        false
      end

      # A receiver that may be one of several classes has none on its record, which {UnitScan} passes over in silence.
      # Its call keeps the cause it has without one.
      def merge(node, record)
        held = (@records[node] ||= record)
        named = record.receiver_class || record.dynamic
        @withheld << node unless named && receiver_of(held) == receiver_of(record)
      end

      def receiver_of(record) = [record.receiver_class, record.kind, record.dynamic]

      def operands(node)
        case node
        when Prism::ReturnNode, Prism::YieldNode, Prism::SuperNode then node.arguments&.arguments || []
        when Prism::SplatNode then [node.expression].compact
        else node.parts.filter_map { |part| part.statements if part.is_a?(Prism::EmbeddedStatementsNode) }
        end
      end

      # The calls under `nodes` with no record. Most operands hold none, and typing those would be waste.
      def gaps(nodes)
        found = []
        pending = nodes.dup
        while (node = pending.pop)
          found << node if node.is_a?(Prism::CallNode) && !@accumulator.recorded?(node)
          node.rigor_each_child { |child| pending << child }
        end
        found
      end

      # Runs the block with the environment's run-wide reporters detached: an `:info` row only this typing would raise
      # must not depend on whether collection is on.
      def quietly(environment)
        extended = environment.rbs_extended_reporter
        crossed = environment.boundary_cross_reporter
        environment.attach_reporters!(rbs_extended_reporter: nil, boundary_cross_reporter: nil)
        yield
      ensure
        environment.attach_reporters!(rbs_extended_reporter: extended, boundary_cross_reporter: crossed)
      end
    end
  end
end
