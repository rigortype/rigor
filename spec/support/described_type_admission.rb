# frozen_string_literal: true

require "prism"
require "strscan"

# 135-M0 (#3555) — reads a type the engine printed (`Type#describe(:short)`, as `dump_type` shows it) far enough to say
# whether it admits a value Ruby printed (`inspect`), without the engine: the runtime soundness matrix must not ask
# the engine whether the engine is right.
#
# `admits(described, inspected)` answers `true`, `false`, or `nil` when either side spells something this reader does
# not know (an object, a refinement it has no rule for). `gradual?(described)` says whether the answer carries a
# gradual part: a `Dynamic[...]`, `untyped` or `top` member, or a generic container named bare (`Array`, `Hash`,
# `Set`), which is how today's floors print.
module DescribedTypeAdmission
  # A literal Ruby value an `inspect` or a type description spells, or NONE.
  NONE = Object.new.freeze

  GENERIC = %w[Array Hash Set Enumerator].freeze
  CLASSES = {
    "Integer" => Integer, "Float" => Float, "Numeric" => Numeric, "String" => String, "Symbol" => Symbol,
    "NilClass" => NilClass, "TrueClass" => TrueClass, "FalseClass" => FalseClass, "Array" => Array, "Hash" => Hash,
    "Object" => Object, "BasicObject" => BasicObject
  }.freeze
  REFINEMENTS = {
    "positive-int" => ->(v) { v.is_a?(Integer) && v.positive? },
    "non-negative-int" => ->(v) { v.is_a?(Integer) && !v.negative? },
    "negative-int" => ->(v) { v.is_a?(Integer) && v.negative? },
    "non-positive-int" => ->(v) { v.is_a?(Integer) && !v.positive? },
    "non-empty-string" => ->(v) { v.is_a?(String) && !v.empty? }
  }.freeze

  # A parsed type: `[:union, members]`, `[:literal, value]`, `[:tuple, types]`,
  # `[:shape, { key => [type, optional] }, open]`, `[:nominal, name, args]`, `[:gradual]`, `[:refined, name, args]`.
  class Parser
    def initialize(text)
      @scanner = StringScanner.new(text)
    end

    def parse
      type = union
      skip_space
      raise ArgumentError, "trailing #{@scanner.rest.inspect}" unless @scanner.eos?

      type
    end

    private

    def skip_space = @scanner.skip(/\s+/)

    def union = union_until_separator

    def postfix
      type = primary
      type = [:union, [type, [:literal, nil]]] while @scanner.skip("?")
      type
    end

    def primary
      skip_space
      if @scanner.skip("[")
        [:tuple, list("]")]
      elsif @scanner.skip("{")
        shape
      elsif (text = @scanner.scan(/"(?:[^"\\]|\\.)*"/))
        [:literal, text.undump]
      elsif (text = @scanner.scan(/-?\d+\.\d+/))
        [:literal, Float(text)]
      elsif (text = @scanner.scan(/-?\d+/))
        [:literal, Integer(text)]
      elsif (text = @scanner.scan(/:[A-Za-z_]\w*[?!=]?/))
        [:literal, text[1..].to_sym]
      elsif (text = @scanner.scan(/[A-Z]\w*(?:::[A-Z]\w*)*/))
        args = @scanner.skip("[") ? list("]") : nil
        %w[Dynamic].include?(text) ? [:gradual] : [:nominal, text, args]
      elsif (text = @scanner.scan(/[a-z][a-z0-9]*(?:-[a-z0-9]+)*/))
        keyword(text)
      else
        raise ArgumentError, "unreadable at #{@scanner.rest.inspect}"
      end
    end

    def keyword(text)
      case text
      when "nil" then [:literal, nil]
      when "true" then [:literal, true]
      when "false" then [:literal, false]
      when "untyped", "top" then [:gradual]
      when "bot" then [:union, []]
      else [:refined, text, @scanner.skip("[") ? list("]") : nil]
      end
    end

    def list(close)
      items = []
      skip_space
      return items if @scanner.skip(close)

      loop do
        items << union_until_separator
        skip_space
        break if @scanner.skip(close)
        raise ArgumentError, "expected , at #{@scanner.rest.inspect}" unless @scanner.skip(",")
      end
      items
    end

    # `union` stops at `,` `]` `}` because `postfix` only consumes what `primary` reads.
    def union_until_separator
      members = [postfix]
      loop do
        skip_space
        break unless @scanner.skip("|")

        members << postfix
      end
      members.size == 1 ? members.first : [:union, members]
    end

    # `{ a: T, ?b: U, "k" => V, ... }`: `?` marks an optional key, `...` an open shape, `readonly` a read-only key.
    def shape
      entries = {}
      open = false
      skip_space
      return [:shape, entries, open] if @scanner.skip("}")

      loop do
        skip_space
        if @scanner.skip("...")
          open = true
        else
          @scanner.skip(/readonly\s+/)
          optional = @scanner.skip("?") ? true : false
          key = shape_key
          entries[key] = [union_until_separator, optional]
        end
        skip_space
        break if @scanner.skip("}")
        raise ArgumentError, "expected , at #{@scanner.rest.inspect}" unless @scanner.skip(",")
      end
      [:shape, entries, open]
    end

    def shape_key
      if (name = @scanner.scan(/[A-Za-z_]\w*[?!]?(?=:\s)/))
        @scanner.skip(":")
        return name.to_sym
      end
      literal = primary
      raise ArgumentError, "shape key at #{@scanner.rest.inspect}" unless literal.first == :literal

      skip_space
      @scanner.skip("=>") or raise ArgumentError, "expected => at #{@scanner.rest.inspect}"
      literal.last
    end
  end

  module_function

  def parse(described)
    Parser.new(described).parse
  rescue ArgumentError
    nil
  end

  # The literal value `text` spells (an `inspect`), or NONE.
  def literal_value(text)
    body = Prism.parse(text).value.statements.body
    body.size == 1 ? literal_node(body.first) : NONE
  rescue StandardError
    NONE
  end

  def literal_node(node)
    case node
    when Prism::IntegerNode, Prism::FloatNode then node.value
    when Prism::StringNode then node.unescaped
    when Prism::SymbolNode then node.unescaped.to_sym
    when Prism::NilNode then nil
    when Prism::TrueNode then true
    when Prism::FalseNode then false
    when Prism::ArrayNode then literal_list(node.elements)
    when Prism::HashNode then literal_pairs(node.elements)
    else NONE
    end
  end

  def literal_list(nodes)
    values = nodes.map { |element| literal_node(element) }
    values.any? { |value| value.equal?(NONE) } ? NONE : values
  end

  def literal_pairs(nodes)
    return NONE unless nodes.all?(Prism::AssocNode)

    pairs = nodes.map { |assoc| [literal_node(assoc.key), literal_node(assoc.value)] }
    pairs.flatten(1).any? { |value| value.equal?(NONE) } ? NONE : pairs.to_h
  end

  # Whether the type `described` admits the value `inspected` spells: true, false, or nil when unknown.
  def admits(described, inspected)
    type = parse(described)
    value = literal_value(inspected)
    return nil if type.nil? || value.equal?(NONE)

    admit(type, value)
  end

  def gradual?(described)
    type = parse(described)
    type.nil? ? described.match?(/Dynamic|untyped|\btop\b/) : gradual_type?(type)
  end

  def gradual_type?(type)
    case type
    in [:gradual] then true
    in [:nominal, name, nil] then GENERIC.include?(name)
    in [:nominal, _, args] then args.any? { |arg| gradual_type?(arg) }
    in [:union | :tuple, members] then members.any? { |member| gradual_type?(member) }
    in [:shape, entries, open] then open || entries.values.any? { |(member, _)| gradual_type?(member) }
    in [:refined, _, args] then Array(args).any? { |arg| gradual_type?(arg) }
    else false
    end
  end

  def admit(type, value)
    case type
    in [:gradual] then true
    in [:literal, literal] then literal.instance_of?(value.class) && literal == value
    in [:union, members] then any_of(members.map { |member| admit(member, value) })
    in [:tuple, types] then admit_tuple(types, value)
    in [:shape, entries, open] then admit_shape(entries, open, value)
    in [:nominal, name, args] then admit_nominal(name, args, value)
    in [:refined, name, args] then admit_refined(name, args, value)
    end
  end

  def admit_tuple(types, value)
    return false unless value.is_a?(Array) && value.size == types.size

    all_of(types.zip(value).map { |member, element| admit(member, element) })
  end

  def admit_shape(entries, open, value)
    return false unless value.is_a?(Hash)
    return false unless open || (value.keys - entries.keys).empty?
    return false unless entries.all? { |key, (_, optional)| optional || value.key?(key) }

    known = value.select { |key, _| entries.key?(key) }
    all_of(known.map { |key, element| admit(entries.fetch(key).first, element) })
  end

  def admit_nominal(name, args, value)
    klass = CLASSES[name]
    return nil if klass.nil?
    return false unless value.is_a?(klass)
    return true if args.nil?

    nominal_args(name, args, value)
  end

  def admit_refined(name, args, value)
    return REFINEMENTS[name]&.call(value) unless name == "non-empty-array"
    return false unless value.is_a?(Array) && !value.empty?

    args.nil? || all_of(value.map { |element| admit(args.first, element) })
  end

  def nominal_args(name, args, value)
    case name
    when "Array" then all_of(value.map { |element| admit(args.first, element) })
    when "Hash"
      all_of(value.flat_map { |key, element| [admit(args.first, key), admit(args.last, element)] })
    end
  end

  def any_of(answers)
    return true if answers.include?(true)

    answers.include?(nil) ? nil : false
  end

  def all_of(answers)
    return false if answers.include?(false)

    answers.include?(nil) ? nil : true
  end
end
