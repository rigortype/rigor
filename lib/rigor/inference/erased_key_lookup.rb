# frozen_string_literal: true

require "prism"

require_relative "../effects/object_effects"
require_relative "../type"
require_relative "erased_key_lookup/census"

module Rigor
  module Inference
    # Issue #4226 — `MAP[element]` for each element of an array whose element literals a block erased.
    #
    # A block that mutates its memo, its index or a value of its own erases the literals of its receiver's elements
    # (`DeepErasure.widen_element_aliases`): `ops` reads `Array[Symbol]` where it was `Array[:add | :sub]`, and
    # `l = MAP[op]` in a later block holds a miss `nil` that no element gives.
    #
    # The type stays erased. When `call.possible-nil-receiver` is about to report on `l`, {#withholds_nil?} reads the
    # elements off the file's syntax. It evaluates nothing (it types the constant `MAP`, as the rules for the call
    # `MAP[op]` do) and writes to no scope, so it can only remove that one report.
    #
    # It answers yes on a proof alone, and does not ask whether a block erased anything:
    #
    # - `l` has one write, a statement `l = MAP[op]` before the call, and the file writes the constant `MAP` once, as a
    #   frozen Hash literal;
    # - `op` is the element parameter of a block on an iterator in {ELEMENT_ITERATORS}, or of `inject`, and
    #   nothing rebinds it;
    # - the block's receiver is a local or an instance variable. Every write of it in the file stores a new array of
    #   literals that nothing else is handed ({#written_elements}), and every mention of it calls a method that only
    #   reads the array and hands it to nobody. An instance variable is mentioned by its reader (`ops` for `@ops`) too,
    #   and no symbol or string but an argument of `attr_reader` may name it;
    # - `MAP` has each of those literals as a key, with a literal other than `nil` as its value;
    # - the file has no call that {Source::ReflectiveCall.reaches_by_name?} answers for.
    class ErasedKeyLookup
      # The iterators that hand their block one element as its first argument.
      ELEMENT_ITERATORS = Ractor.make_shareable(Rigor::Effects::ObjectEffects.selector_set(:element_iterators))
      MEMO_FIRST = Ractor.make_shareable(Rigor::Effects::ObjectEffects.selector_set(:memo_first))

      SELF_RESULTS = %w[self self_block].freeze
      VARIABLE_READS = [Prism::LocalVariableReadNode, Prism::InstanceVariableReadNode].freeze
      VARIABLE_WRITES = [Prism::LocalVariableWriteNode, Prism::InstanceVariableWriteNode].freeze
      # A method that Ruby itself calls only where the source has a call of that name. A `for` calls `each`.
      CALLED_BY_NAME = /\A(?!to_|method_missing|(?:each|call)\z)\w+[!?]?\z/
      private_constant :MEMO_FIRST, :CALLED_BY_NAME, :SELF_RESULTS, :VARIABLE_READS, :VARIABLE_WRITES

      def initialize(root)
        @root = root
        @elements = {}.compare_by_identity
      end

      # Whether the `nil` in the local that `call_node` is called on is one that no element of the array gives.
      def withholds_nil?(call_node, scope_index)
        return false if census.reflects?

        write = sole_write_before(call_node.receiver)
        map, key = lookup_parts(write.value) if write
        array = iterated_array(key) if key
        scope = scope_index[write] if array
        return false if scope.nil?

        holds_keys?(scope.type_of(map), held_elements(array))
      end

      private

      # The one write of the local `read` reads, where it is a statement of a list that `read` is in too. Ruby reads a
      # name as a local only past its first write, so the write has run whenever `read` runs.
      def sole_write_before(read)
        write = sole_binder(read)
        return nil unless write.instance_of?(Prism::LocalVariableWriteNode)

        list = census.parent(write)
        return nil unless list.instance_of?(Prism::StatementsNode)

        node = read
        node = census.parent(node) until node.nil? || node.equal?(list)
        write if node
      end

      def sole_binder(read)
        writes = census.mentions(read).writes
        writes.first if writes.size == 1
      end

      # `[MAP, op]` of `MAP[op]`, or nil. Nothing can change a frozen Hash, under whatever name.
      def lookup_parts(node)
        return nil unless node.instance_of?(Prism::CallNode) && node.name == :[]

        map = node.receiver
        key = node.arguments&.arguments&.first
        [map, key] if map.instance_of?(Prism::ConstantReadNode) && frozen_hash?(census.constant_writes(map.name))
      end

      def frozen_hash?(writes)
        value = writes.first.value if writes.size == 1 && writes.first.instance_of?(Prism::ConstantWriteNode)
        hash = value.receiver if value.instance_of?(Prism::CallNode) && value.name == :freeze
        hash.instance_of?(Prism::HashNode) && hash.elements.all?(Prism::AssocNode)
      end

      # The variable read whose elements the block parameter `key` takes one by one, or nil.
      def iterated_array(key)
        block = census.frame(key)
        call = census.parent(block)
        return nil unless call.instance_of?(Prism::CallNode) && element_parameter?(key, block, call.name)

        call.receiver if VARIABLE_READS.include?(call.receiver.class)
      end

      def element_parameter?(key, block, selector)
        memo_first = MEMO_FIRST.include?(selector)
        return false unless memo_first || ELEMENT_ITERATORS.include?(selector)

        parameters = block.parameters
        return false unless parameters.instance_of?(Prism::BlockParametersNode) && parameters.parameters

        binder = sole_binder(key)
        !binder.nil? && binder.equal?(parameters.parameters.requireds[memo_first ? 1 : 0])
      end

      # The values of all the elements the array in the variable `read` reads can have, or nil. Many blocks may ask
      # about one variable, so the answer is kept.
      def held_elements(read)
        found = census.mentions(read)
        @elements[found] ||= [(written_elements(found.writes) if only_read_everywhere?(read, found))]
        @elements[found].first
      end

      def only_read_everywhere?(read, found)
        return false unless found.reads.all? { |mention| only_read?(mention) }
        return true if read.instance_of?(Prism::LocalVariableReadNode)

        reader = read.name.name.delete_prefix("@")
        !census.named?(reader) && census.calls(reader.to_sym).all? { |call| only_read?(call) }
      end

      # A parameter, an open value and a multiple assignment make it nil, as does an instance variable without a write.
      def written_elements(writes)
        lists = writes.map { |write| new_array_elements(write.value) if stored_alone?(write) }
        lists.flatten(1) unless lists.empty? || lists.include?(nil)
      end

      # Whether nobody but its variable is handed the array `write` stores: `all = ops = [...]` holds it twice. `new`
      # drops what `initialize` answers.
      def stored_alone?(write)
        return false unless VARIABLE_WRITES.include?(write.class)

        taker = value_taker(write)
        taker.nil? || (taker.instance_of?(Prism::DefNode) && taker.name == :initialize && dropped?(write))
      end

      # The elements of `[:add, :sub]` or of `list.map { |s| s == "+" ? :add : :sub }`, frozen or not; nil for any
      # other expression. Each evaluation makes a new array, and no element depends on a type. A `map` is
      # taken for the one of Array or Enumerable unless the file may define another.
      def new_array_elements(node)
        return literal_values(node.elements) if node.instance_of?(Prism::ArrayNode)
        return nil unless node.instance_of?(Prism::CallNode) && node.arguments.nil?
        return new_array_elements(node.receiver) if node.name == :freeze
        return nil unless node.name == :map && node.block.instance_of?(Prism::BlockNode)
        return nil if census.named?("map") || census.defines?("map") || census.defines?("method_missing")

        branch_values(node.block.body) unless census.jumps?(node.block)
      end

      # The values a list of one statement can have, where each is a literal.
      def branch_values(list)
        return nil unless list.instance_of?(Prism::StatementsNode) && list.body.size == 1

        node = list.body.first
        return literal_values([node]) unless node.instance_of?(Prism::IfNode)

        taken = branch_values(node.statements)
        other = branch_values(node.subsequent.statements) if node.subsequent.instance_of?(Prism::ElseNode)
        taken + other if taken && other
      end

      # The values of Symbol and Integer literals, which nothing can mutate; nil where another node is among them.
      def literal_values(nodes)
        values = nodes.map do |node|
          case node
          when Prism::SymbolNode then node.unescaped.to_sym if node.unescaped.valid_encoding?
          when Prism::IntegerNode then node.value
          end
        end
        values unless values.include?(nil)
      end

      # Whether the read `node` is the receiver (an argument sits in an `ArgumentsNode`) of a call that leaves an Array
      # as it is and hands it to nobody.
      def only_read?(node)
        call = census.parent(node)
        return false unless call.instance_of?(Prism::CallNode)

        row = Effects::ObjectEffects.row("Array", call.name)
        return false if row.nil? || row.values("receiver") != ["reads"]
        return false if row.values("yields").include?("self") || row.values("rebinds_self").any?

        kinds = results(row)
        !kinds.empty? && (!kinds.intersect?(SELF_RESULTS) || dropped?(call))
      end

      # What `row` says the result of `call` may be. The Enumerator a call without a block answers is left out: it
      # answers what the call with a block does, which is among the rest, and where nothing is left (`to_enum`) the
      # caller declines.
      def results(row) = row.values("result") - ["holds_self"]

      # Whether nothing in the file is handed the value of `node`. Where a method answers it, every call of a method of
      # that name (a `super` to it too) is a statement whose value goes nowhere, and nothing names the method.
      def dropped?(node)
        taker = value_taker(node)
        return taker.nil? unless taker.instance_of?(Prism::DefNode)

        taker.name.match?(CALLED_BY_NAME) && !census.named?(taker.name.name) &&
          census.calls(taker.name).all? { |call| value_taker(call).nil? }
      end

      # The node that may be handed the value of `node`: nil where `node` is a statement whose value is dropped, the
      # `def` where it is what a method answers.
      def value_taker(node)
        list = census.parent(node)
        return list unless list.instance_of?(Prism::StatementsNode)
        return nil unless list.body.last.equal?(node)

        owner = census.parent(list)
        case owner
        when Prism::ProgramNode, Prism::WhileNode, Prism::UntilNode, Prism::ForNode then nil
        when Prism::IfNode, Prism::UnlessNode then value_taker(owner)
        else owner
        end
      end

      # Whether `map` has a literal other than `nil` at each key. A key is found as `Hash#[]` finds it, by `eql?`: `0`
      # is not the key `0.0`. A `String` a signature declares may be `nil` in Ruby (`ARGV[0]`), so it is no proof.
      def holds_keys?(map, keys)
        !keys.nil? && map.is_a?(Type::HashShape) && keys.all? do |key|
          value = map.pairs[key]
          map.required_key?(key) && value.is_a?(Type::Constant) && !value.value.nil?
        end
      end

      # Taken the first time a report asks.
      def census = (@census ||= Census.new(@root))
    end
  end
end
