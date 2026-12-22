# frozen_string_literal: true

require "prism"

# Issue #3773 S1 — the form list of the optimistic-read doubt matrix (spec/support/optimistic_doubt_matrix.rb), and
# the Prism node classes it leaves out.
module OptimisticDoubtForms
  # `code` binds `v`; `%<c>s` is the carrier, `%<d>s` a proof of the same type, and `k` the method's one parameter,
  # which the witness passes as `true`. `covers` names the Prism node classes the value passes through, which the
  # totality check holds the form list to. `helper` is top-level code the form needs, once per program.
  Form = Data.define(:name, :code, :covers, :helper)

  def self.form(name, code, covers = [], helper: nil)
    Form.new(name: name, code: code, covers: covers.map { |short| Prism.const_get(:"#{short}Node") }, helper: helper)
  end

  HELPERS = {
    box: "class DoubtBox\n  attr_reader :v\n  def initialize = @v = %<c>s\nend\n",
    open: "class DoubtOpen\n  attr_accessor :v\nend\n",
    cvar: "class DoubtCvar\n  @@v = %<c>s\n  def self.v = @@v\nend\n",
    const: "DOUBT_CONST = %<c>s\n",
    const_path: "module DoubtNs; end\nDoubtNs::V = %<c>s\n",
    class_body: "DOUBT_CLASS_BODY = class DoubtClassBody\n  %<c>s\nend\n",
    module_body: "DOUBT_MODULE_BODY = module DoubtModuleBody\n  %<c>s\nend\n",
    default: "def doubt_default(x = %<c>s) = x\n",
    default_keyword: "def doubt_default_keyword(x: %<c>s) = x\n",
    presence: "class Object\n  def present? = true\nend\nclass NilClass\n  def present? = false\nend\n",
    lookup: "def doubt_lookup = %<c>s\n",
    returner: "def doubt_return\n  return %<c>s\nend\n",
    identity: "def doubt_identity(x) = x\n",
    keyword: "def doubt_keyword(x:) = x\n",
    yielder: "def doubt_yield = yield\n",
    supers: "class DoubtBase\n  def m = %<c>s\n  def n = %<c>s\nend\n" \
            "class DoubtSub < DoubtBase\n  def m = super\n  def n = super()\nend\n",
    reopen: "class NilClass\n  def doubt_label = :none\nend\n" \
            "class String\n  def doubt_label = :some\nend\nclass Integer\n  def doubt_label = :some\nend\n"
  }.freeze

  FORMS = [
    # Bindings.
    form(:direct, "v = %<c>s", %w[LocalVariableWrite Call]),
    form(:copy, "w = %<c>s\nv = w", %w[LocalVariableRead]),
    form(:chain_assign, "_a = v = %<c>s"),
    # A write in value position: its value is the right-hand side's (`resolve_write` and its siblings).
    form(:write_value, "v = (_w = %<c>s)"),
    form(:or_write_value, "w = nil\nv = (w ||= %<c>s)"),
    form(:and_write_value, "w = %<d>s\nv = (w &&= %<c>s)"),
    form(:attribute_write_value, "o = DoubtOpen.new\nv = (o.v = %<c>s)", helper: :open),
    form(:paren, "v = (%<c>s)", %w[Parentheses]),
    form(:paren_multi, "v = (w = %<c>s; w)", %w[Statements]),
    form(:multi_literal, "v, _w = %<c>s, 2", %w[MultiWrite LocalVariableTarget]),
    form(:splat, "v, = *[%<c>s]", %w[Splat ImplicitRest]),
    form(:tuple_destructure, "t = [%<c>s, 1]\nv, = t"),
    form(:nested_target, "(v, _w), _x = [[%<c>s, 1], 2]", %w[MultiTarget]),
    form(:or_write, "v = nil\nv ||= %<c>s", %w[LocalVariableOrWrite]),
    form(:and_write, "v = %<d>s\nv &&= %<c>s", %w[LocalVariableAndWrite]),
    form(:operator_write, "v = %<d>s\nv += %<c>s", %w[LocalVariableOperatorWrite]),
    form(:ivar, "@doubt_v = %<c>s\nv = @doubt_v", %w[InstanceVariableWrite InstanceVariableRead]),
    form(:ivar_or_write, "@doubt_o = nil\n@doubt_o ||= %<c>s\nv = @doubt_o", %w[InstanceVariableOrWrite]),
    form(:ivar_other_method, "v = DoubtBox.new.v", helper: :box),
    form(:global, "$doubt_g = %<c>s\nv = $doubt_g", %w[GlobalVariableWrite GlobalVariableRead]),
    form(:global_or_write, "$doubt_o = nil\n$doubt_o ||= %<c>s\nv = $doubt_o", %w[GlobalVariableOrWrite]),
    form(:class_variable, "v = DoubtCvar.v", %w[ClassVariableWrite ClassVariableRead], helper: :cvar),
    form(:constant, "v = DOUBT_CONST", %w[ConstantWrite ConstantRead], helper: :const),
    form(:constant_path, "v = DoubtNs::V", %w[ConstantPathWrite ConstantPath], helper: :const_path),
    form(:index_write, "t = [1, 2]\nt[0] = %<c>s\nv = t[0]"),
    form(:index_or_write, "t = [nil]\nt[0] ||= %<c>s\nv = t[0]", %w[IndexOrWrite]),
    form(:attribute_write, "o = DoubtOpen.new\no.v = %<c>s\nv = o.v", helper: :open),
    form(:attribute_or_write, "o = DoubtOpen.new\no.v ||= %<c>s\nv = o.v", %w[CallOrWrite], helper: :open),
    form(:push, "t = []\nt << %<c>s\nv = t[0]"),
    form(:hash_store, "h = {}\nh[:v] = %<c>s\nv = h[:v]"),
    # Conditionals, sequences and loops.
    form(:ternary, "v = (k ? %<c>s : %<d>s)", %w[If Else]),
    form(:if_value, "v = if k then %<c>s else %<d>s end"),
    form(:unless_value, "v = unless k then %<d>s else %<c>s end", %w[Unless]),
    form(:modifier_if, "v = %<d>s\nv = %<c>s if k"),
    form(:case_value, "v = case k when true then %<c>s else %<d>s end", %w[Case When]),
    form(:case_in, "v = (case k; in true then %<c>s; else %<d>s; end)", %w[CaseMatch In]),
    form(:begin_value, "v = begin; %<c>s; end", %w[Begin]),
    form(:begin_rescue, "v = begin\n  %<c>s\nrescue StandardError\n  %<d>s\nend", %w[Rescue]),
    form(:begin_ensure, "v = begin\n  %<c>s\nensure\n  k\nend", %w[Ensure]),
    form(:rescue_modifier, "v = (%<c>s rescue %<d>s)", %w[RescueModifier]),
    form(:and_value, "v = (:on && %<c>s)", %w[And]),
    form(:or_nil, "v = (%<c>s || nil)", %w[Or]),
    form(:or_default, "v = (%<c>s || %<d>s)"),
    form(:while_break, "v = while true do break %<c>s end", %w[While Break]),
    form(:until_break, "v = until false do break %<c>s end", %w[Until]),
    form(:for_index, "v = nil\nfor w in [%<c>s] do v = w end", %w[For]),
    form(:singleton_class_body, "v = class << self; %<c>s; end", %w[SingletonClass]),
    # A class or module body cannot stand in a method, so its value reaches `v` through a constant. The constant
    # store leaks by itself (the `constant` row), so these two rows show the body's leak only once that one holds.
    form(:class_body, "v = DOUBT_CLASS_BODY", %w[Class], helper: :class_body),
    form(:module_body, "v = DOUBT_MODULE_BODY", %w[Module], helper: :module_body),
    # Containers and literals.
    form(:tuple_index, "v = [%<c>s, 1][0]", %w[Array]),
    form(:tuple_first, "v = [%<c>s, 1].first"),
    form(:tuple_local, "t = [%<c>s, 1]\nv = t[0]"),
    form(:tuple_last, "t = [1, %<c>s]\nv = t.last"),
    form(:hash_slot, "h = { v: %<c>s }\nv = h[:v]", %w[Hash Assoc]),
    form(:hash_fetch, "h = { v: %<c>s }\nv = h.fetch(:v)"),
    form(:hash_dig, "h = { v: { w: %<c>s } }\nv = h.dig(:v, :w)"),
    form(:hash_values, "h = { v: %<c>s }\nv = h.values.first"),
    form(:hash_pattern, "h = { v: %<c>s }\nh => { v: }", %w[MatchRequired HashPattern]),
    form(:array_pattern, "t = [%<c>s, 1]\nt => [v, _]", %w[ArrayPattern]),
    form(:find_pattern, "v = nil\n[:a, %<c>s] in [*, :a, v, *]", %w[MatchPredicate FindPattern]),
    form(:capture_pattern, "[%<c>s] => [_ => v]", %w[CapturePattern]),
    form(:array_conversion, "v = Array(%<c>s).first"),
    form(:range_end, "v = (%<d>s..%<c>s).end", %w[Range]),
    form(:struct_member, "v = Struct.new(:v).new(%<c>s).v"),
    form(:interpolated_string, "v = \"\#{%<c>s}\"", %w[InterpolatedString EmbeddedStatements]),
    form(:interpolated_symbol, "v = :\"\#{%<c>s}\"", %w[InterpolatedSymbol]),
    form(:interpolated_regexp, "v = /\#{%<c>s}/", %w[InterpolatedRegularExpression]),
    # Calls.
    form(:itself, "v = %<c>s.itself"),
    form(:dup, "v = %<c>s.dup"),
    form(:safe_navigation, "v = %<c>s&.itself"),
    form(:then_block, "v = %<c>s.then { |x| x }", %w[Block BlockParameters Parameters RequiredParameter]),
    form(:then_it, "v = %<c>s.then { it }", %w[ItLocalVariableRead ItParameters]),
    form(:then_numbered, "v = %<c>s.then { _1 }", %w[NumberedParameters]),
    form(:tap, "v = %<c>s.tap { }"),
    form(:block_return, "v = [1].map { %<c>s }.first"),
    form(:block_then, "v = 1.then { %<c>s }"),
    form(:next_value, "v = [1].map { next %<c>s }.first", %w[Next]),
    form(:block_parameter, "v = nil\n[%<c>s].each { |x| v = x }"),
    form(:block_destructure, "v = nil\n[[%<c>s, 1]].each { |(a, _b)| v = a }"),
    form(:block_pass, "v = [%<c>s].map(&:itself).first", %w[BlockArgument]),
    form(:element_call, "v = %<c>s.succ"),
    # Predicates over the carrier.
    form(:nil_predicate, "v = %<c>s.nil?"),
    form(:presence_predicate, "v = %<c>s.present?", helper: :presence),
    form(:negation, "v = !%<c>s"),
    form(:nil_comparison, "v = %<c>s == nil"),
    form(:class_predicate, "v = %<c>s.is_a?(%<klass_one>s)"),
    form(:literal_comparison, "v = %<c>s == %<literal>s"),
    form(:to_s_comparison, "v = %<c>s.to_s != \"\""),
    form(:argument_position, "v = [%<literal>s, %<d>s].include?(%<c>s)", %w[Arguments]),
    form(:pattern_predicate, "v = (%<c>s in %<klass_pattern>s)"),
    form(:defined, "v = defined?(%<c>s)", %w[Defined]),
    form(:reopened_nil_class, "v = %<c>s.doubt_label == :some", helper: :reopen),
    # Narrowing a marked binding.
    form(:narrow_class, "v = %<c>s\nreturn :other if v.is_a?(%<member>s)"),
    form(:narrow_case, "v = %<c>s\ncase v\nwhen %<member>s then return :other\nend"),
    form(:narrow_equality, "v = %<c>s\nreturn :other if v == :other"),
    form(:narrow_then_copy, "w = %<c>s\nreturn :other if w.is_a?(%<member>s)\nv = w"),
    form(:narrow_respond_to, "v = %<c>s\nreturn :other if v.respond_to?(:doubt_missing)"),
    form(:narrow_kind_of, "v = %<c>s\nreturn :other if v.kind_of?(%<member>s)"),
    form(:narrow_instance_of, "v = %<c>s\nreturn :other if v.instance_of?(%<member>s)"),
    form(:narrow_inequality, "v = %<c>s\nreturn :other unless v != :other"),
    form(:narrow_or, "v = %<c>s\nreturn :other if v.is_a?(%<member>s) || v == :other"),
    form(:narrow_ivar, "@v = %<c>s\nreturn :other if @v.is_a?(%<member>s)\nv = @v"),
    form(:narrow_case_in, "v = %<c>s\ncase v\nin %<member>s then return :other\nelse 0\nend"),
    form(:narrow_nil_guard, "v = %<c>s\nraise \"miss\" if v.nil?"),
    form(:narrow_truthy_guard, "v = %<c>s\nraise \"miss\" unless v"),
    form(:narrow_class_guard, "v = %<c>s\nraise \"miss\" unless v.is_a?(%<klass_one>s)"),
    # Stores.
    form(:method_return, "v = doubt_lookup", %w[Def], helper: :lookup),
    form(:return_keyword, "v = doubt_return", %w[Return], helper: :returner),
    form(:parameter, "v = doubt_identity(%<c>s)", helper: :identity),
    form(:default_parameter, "v = doubt_default", %w[OptionalParameter], helper: :default),
    form(:default_keyword_parameter, "v = doubt_default_keyword", %w[OptionalKeywordParameter],
         helper: :default_keyword),
    form(:keyword_parameter, "v = doubt_keyword(x: %<c>s)", %w[KeywordHash RequiredKeywordParameter],
         helper: :keyword),
    form(:yield_value, "v = doubt_yield { %<c>s }", %w[Yield], helper: :yielder),
    form(:forwarding_super, "v = DoubtSub.new.m", %w[ForwardingSuper], helper: :supers),
    form(:super_call, "v = DoubtSub.new.n", %w[Super], helper: :supers),
    form(:lambda_call, "w = %<c>s\nf = -> { w }\nv = f.call"),
    form(:lambda_literal, "v = -> { %<c>s }", %w[Lambda]),
    form(:nested_def, "v = (def doubt_inner = %<c>s)")
  ].freeze

  # The node classes no form covers, each with the reason it needs none. The spec holds the two lists to Prism's
  # node classes: a class is covered or listed here, never both, so a node kind Prism adds is a decision.
  #
  # - `:literal` evaluates no sub-expression (checked: the class has no child-node field, but for `1i`, whose child
  #   is its numeric literal), so no doubt is inside it.
  # - `:piece` is a syntactic part of an expression a form covers, never a value by itself.
  # - `:jump` leaves its position without a value there, and carries none elsewhere.
  # - `:definition` yields `nil` and evaluates no expression of the program.
  # - `:unmeasured` is a value form the matrix does not hold yet; the text says which form it is the sibling of.
  # - `:blind` is a class only blind forms cover: the consumers conclude nothing through them even from the
  #   control, so the matrix cannot show whether the mark survives. The spec computes this list from the pins.
  UNCOVERED = {
    literal: %w[
      BackReferenceRead False Float Imaginary Integer MatchLastLine Nil NumberedReferenceRead Rational
      RegularExpression Self SourceEncoding SourceFile SourceLine String Symbol True XString
    ],
    piece: %w[
      AlternationPattern AssocSplat BlockLocalVariable BlockParameter CallTarget ClassVariableTarget ConstantPathTarget
      ConstantTarget EmbeddedVariable ErrorRecovery ForwardingArguments ForwardingParameter GlobalVariableTarget
      Implicit IndexTarget InstanceVariableTarget KeywordRestParameter Missing NoBlockParameter NoKeywordsParameter
      PinnedExpression PinnedVariable Program RestParameter
      ShareableConstant
    ],
    jump: %w[Redo Retry],
    definition: %w[AliasGlobalVariable AliasMethod PostExecution PreExecution Undef],
    blind: {
      "CallOrWrite" => "attribute_or_write: an attribute read back is typed from the reader, not the write",
      "CapturePattern" => "capture_pattern: the capture is bound without the element's type",
      "ClassVariableRead" => "class_variable: a class variable read concludes nothing",
      "ClassVariableWrite" => "class_variable: a class variable read concludes nothing",
      "Defined" => "defined: `defined?` is typed `String?` whatever its operand",
      "For" => "for_index: a `for` index assigned in the body joins with the `nil` before the loop",
      "ForwardingSuper" => "forwarding_super: a `super` return is not inferred",
      "ImplicitRest" => "splat: a splatted right-hand side loses the tuple",
      "OptionalKeywordParameter" => "default_keyword_parameter: a default's type does not reach the return",
      "OptionalParameter" => "default_parameter: a default's type does not reach the return",
      "Splat" => "splat: a splatted right-hand side loses the tuple",
      "Super" => "super_call: a `super` return is not inferred"
    },
    unmeasured: {
      "CallAndWrite" => "attribute_or_write, for `&&=`",
      "CallOperatorWrite" => "attribute_or_write, for an operator",
      "ClassVariableAndWrite" => "and_write, on a class variable",
      "ClassVariableOperatorWrite" => "operator_write, on a class variable",
      "ClassVariableOrWrite" => "or_write, on a class variable",
      "ConstantAndWrite" => "and_write, on a constant",
      "ConstantOperatorWrite" => "operator_write, on a constant",
      "ConstantOrWrite" => "or_write, on a constant",
      "ConstantPathAndWrite" => "and_write, on a constant path",
      "ConstantPathOperatorWrite" => "operator_write, on a constant path",
      "ConstantPathOrWrite" => "or_write, on a constant path",
      "FlipFlop" => "a boolean over two predicates; no carrier value passes through it",
      "GlobalVariableAndWrite" => "and_write, on a global",
      "GlobalVariableOperatorWrite" => "operator_write, on a global",
      "IndexAndWrite" => "index_or_write, for `&&=`",
      "IndexOperatorWrite" => "index_or_write, for an operator",
      "InstanceVariableAndWrite" => "and_write, on an instance variable",
      "InstanceVariableOperatorWrite" => "operator_write, on an instance variable",
      "InterpolatedMatchLastLine" => "interpolated_regexp, as a bare condition",
      "InterpolatedXString" => "interpolated_string; the witness would run a subshell",
      "MatchWrite" => "a regexp's named captures, which are typed with their `nil`"
    }
  }.freeze
end
