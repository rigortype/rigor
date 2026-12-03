# frozen_string_literal: true

require "rigor/inference/slot_landing"

# 3487-G1 (#3571) — the CRuby half of the slot oracle (ADR-116 WD15). It builds a callee from a parameter list with
# `eval`, hands it sentinel values, and reads back which value landed in which slot, as the supply indices
# `Rigor::Inference::SlotLanding` answers in. The interpreter running the suite is the semantics.
#
# A callee's body answers `[slot values, rest value]`: the positional slots in declaration order and the rest (nil
# without a named one). {decode} turns each value into the index of the supplied value it is, `ABSENT` for a slot
# left at `nil` or at its default, the supply's size for a Hash the supply does not hold (the call's keywords,
# landed as one more positional), or `:unknown`.
#
# The keywords of a call are passed only when the row supplies some: `callee.call(*values, **{})` is not
# `callee.call(*values)` to CRuby (see the oracle spec's "empty keyword splat" example).
module SlotOracle
  ABSENT = Rigor::Inference::SlotLanding::ABSENT
  # The default of every generated optional parameter, so a slot left at its default is told from a landed value.
  DEFAULT = Object.new.freeze
  RAISED = :raised

  # The keyword tail of a generated parameter list, and the demand `SlotDemand` projects it onto.
  KEYWORD_TAILS = {
    none: nil, optional: "k: ::SlotOracle::DEFAULT", required: "k:", rest: "**kw", forbidden: "**nil"
  }.freeze
  KEYWORD_DEMANDS = {
    none: :none, optional: :declared, required: :declared, rest: :declared, forbidden: :forbidden
  }.freeze

  @callees = {}

  module_function

  # Every `[required, optional, rest, post]` in the given bounds.
  def demands(required: 0..3, optional: 0..2, post: 0..2)
    required.to_a.product(optional.to_a, [false, true], post.to_a)
  end

  def slot_names(required, optional, post)
    Array.new(required) { |i| "r#{i}" } + Array.new(optional) { |i| "o#{i}" } + Array.new(post) { |i| "p#{i}" }
  end

  # The parameter list of a demand as source. `rest` is the rest's spelling (`"*rest"`, `"*"`) or false.
  def parameter_list(required, optional, rest, post, keywords: :none)
    parts = Array.new(required) { |i| "r#{i}" }
    parts.concat(Array.new(optional) { |i| "o#{i} = ::SlotOracle::DEFAULT" })
    parts << (rest == true ? "*rest" : rest) if rest
    parts.concat(Array.new(post) { |i| "p#{i}" })
    parts << KEYWORD_TAILS.fetch(keywords) unless keywords == :none
    parts.join(", ")
  end

  def result_expression(required, optional, rest, post)
    "[[#{slot_names(required, optional, post).join(', ')}], #{[true, '*rest'].include?(rest) ? 'rest' : 'nil'}]"
  end

  # A lambda or proc with the parameter list `list` (nil for none between the bars) whose body is `result`.
  def callee(kind, list, result)
    bars = list.nil? ? "" : "|#{list}| "
    source = "#{kind == :lambda ? 'lambda' : 'proc'} { #{bars}#{result} }"
    # The oracle's whole method: the callee is generated source, read by the interpreter under test.
    @callees[source] ||= eval(source, TOPLEVEL_BINDING.dup, __FILE__, __LINE__) # rubocop:disable Security/Eval
  end

  # A lambda that assigns its one argument to `front` targets, a splat when `rest`, and `back` targets.
  def multiple_assignment(front, rest, back)
    targets = Array.new(front) { |i| "r#{i}" }
    targets << "*rest" if rest
    targets.concat(Array.new(back) { |i| "p#{i}" })
    left = targets.size == 1 && !rest ? "#{targets.first}," : targets.join(", ")
    source = "lambda { |values| #{left} = values; #{result_expression(front, 0, rest, back)} }"
    @callees[source] ||= eval(source, TOPLEVEL_BINDING.dup, __FILE__, __LINE__) # rubocop:disable Security/Eval
  end

  def yielder(*values) = yield(*values)

  def keyword_yielder(*values, **keywords) = yield(*values, **keywords)

  # What CRuby lands. `how` is `:call` (`callee.call`) or `:yield` (a method yields to it as its block).
  # @return the callee's `[slot values, rest value]`, or {RAISED} on an `ArgumentError`.
  def land(callee, values, how: :call, keywords: nil)
    if how == :yield
      keywords ? keyword_yielder(*values, **keywords, &callee) : yielder(*values, &callee)
    else
      keywords ? callee.call(*values, **keywords) : callee.call(*values)
    end
  rescue ArgumentError
    RAISED
  end

  # @param supply — the values the indices count: the call's, or a spread Array's elements.
  # @return `[slot indices, rest indices]` in `SlotLanding.fixed`'s terms, or nil when the call raised.
  def decode(result, supply)
    return nil if result == RAISED

    slots, rest = result
    [slots.map { |value| decode_value(value, supply) }, rest&.map { |value| decode_value(value, supply) }]
  end

  def decode_value(value, supply)
    return value if value == :skipped
    return ABSENT if value.nil? || value.equal?(DEFAULT)

    index = supply.index { |supplied| supplied.equal?(value) }
    return index if index

    value.is_a?(Hash) ? supply.size : :unknown
  end

  # `SlotLanding.fixed`'s answer in {decode}'s shape.
  def expected(landing)
    return nil if landing.nil?

    slots, rest = landing
    [slots, rest&.to_a]
  end

  def sentinels(count, prefix = "s") = Array.new(count) { |i| :"#{prefix}#{i}" }
end
