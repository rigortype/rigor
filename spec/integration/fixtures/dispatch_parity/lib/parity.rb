# frozen_string_literal: true

# ADR-116 WD14 G-P: the RBS tier's parity fixture (#3570). Every call below is a row of
# `spec/rigor/inference/method_dispatcher/dispatch_parity_spec.rb`, named by its `# row:` label; the spec reads the
# `dump.type` diagnostics of each row in column order (the call's return first, then the block parameter).
#
# Marker rows: overload i of a `K` method returns `:r<i>` and yields `P<i>`, so the two dumps name the overloads the
# return path and the block probe each read. Pinned rows read a rule no marker shows. Nothing here runs; the classes
# exist only so the file names them.
class P0; end
class P1; end
class P2; end
class P3; end
class SubE < StandardError; end
class Src; end
class K; end
class K2; end
class Box; end
class Each3; end

class Rows
  def markers(any, flag)
    src = Src.new
    k = K.new
    k2 = K2.new
    u = src.int_or_str
    n = src.numeric
    xs = src.ints
    bi = src.box_int
    sealed = k.mk_sealed(any)
    unsealed = k.mk_unsealed(any)
    rcv = flag ? k : k2
    Rigor.dump_type(k.pos(1) { |v| Rigor.dump_type(v) }) # row: pos_int
    Rigor.dump_type(k.pos("s") { |v| Rigor.dump_type(v) }) # row: pos_str
    Rigor.dump_type(k.pos(u) { |v| Rigor.dump_type(v) }) # row: pos_union
    Rigor.dump_type(k.pos(any) { |v| Rigor.dump_type(v) }) # row: pos_any
    Rigor.dump_type(k.gra(any, 1) { |v| Rigor.dump_type(v) }) # row: gra_any
    Rigor.dump_type(k.flo(sealed) { |v| Rigor.dump_type(v) }) # row: facet_sealed
    Rigor.dump_type(k.pos(unsealed) { |v| Rigor.dump_type(v) }) # row: facet_unsealed
    Rigor.dump_type(k.flo(n) { |v| Rigor.dump_type(v) }) # row: sup_numeric
    Rigor.dump_type(k.kw(k: 1) { |v| Rigor.dump_type(v) }) # row: kw_int
    Rigor.dump_type(k.kw(k: u) { |v| Rigor.dump_type(v) }) # row: kw_union
    Rigor.dump_type(k.kw(k: any) { |v| Rigor.dump_type(v) }) # row: kw_any
    Rigor.dump_type(k.kwp(u, k: 1) { |v| Rigor.dump_type(v) }) # row: kwp_union
    Rigor.dump_type(k.pos(*xs) { |v| Rigor.dump_type(v) }) # row: pos_splat
    Rigor.dump_type(k.pos(:sym) { |v| Rigor.dump_type(v) }) # row: pos_sym
    Rigor.dump_type(k.blk(1)) # row: blk_none
    Rigor.dump_type(k.blk(1) { |v| Rigor.dump_type(v) }) # row: blk_given
    Rigor.dump_type(k.sng(P3) { |v| Rigor.dump_type(v) }) # row: singleton_t
    Rigor.dump_type(bi.me { |v| Rigor.dump_type(v) }) # row: self_generic
    Rigor.dump_type(k.me { |v| Rigor.dump_type(v) }) # row: self_plain
    Rigor.dump_type(rcv.pos(1) { |v| Rigor.dump_type(v) }) # row: union_receiver
  end

  def pinned(any)
    src = Src.new
    k = K.new
    u = src.int_or_str
    h = src.sym_ints
    bi = src.box_int
    bs = src.box_str
    Rigor.dump_type(SubE.new("x").message) # row: core_ancestor
    Rigor.dump_type(k.vt(1, 2)) # row: type_var_vt
    Rigor.dump_type(k.fold(0) { |x| x }) # row: type_var_fold
    Rigor.dump_type(h.merge!({ b: 2 })) # row: merge_blockless
    Rigor.dump_type(h.merge!({ b: 2 }) { |_key, old, _new| old }) # row: merge_block
    k.inf { |v| Rigor.dump_type(v) } # row: decline_inferred
    Rigor.dump_type(k.ovr { |v| Rigor.dump_type(v) }) # row: decline_override
    k.priv { |v| Rigor.dump_type(v) } # row: decline_private
    Rigor.dump_type(k <=> k) # row: identity_spaceship
    Rigor.dump_type(bi.same(bs) { |v| Rigor.dump_type(v) }) # row: selector_self_other
    Rigor.dump_type(bi.same(bi) { |v| Rigor.dump_type(v) }) # row: selector_self_same
    Rigor.dump_type(bi.same(bs, **h) { |v| Rigor.dump_type(v) }) # row: dsp_self_other
    Rigor.dump_type(k.pos(src.int_or_sym, **h) { |v| Rigor.dump_type(v) }) # row: dsp_union_untaken
    Rigor.dump_type(k.gra(*any) { |v| Rigor.dump_type(v) }) # row: gra_splat
    Rigor.dump_type(k.vary(**h) { |v| Rigor.dump_type(v) }) # row: dsp_one_overload
    Rigor.dump_type(k.pos(1, **h) { |v| Rigor.dump_type(v) }) # row: dsp_literal
    Rigor.dump_type(k.pos(u, **h) { |v| Rigor.dump_type(v) }) # row: dsp_union
    Rigor.dump_type(k.pos4(u, u, u, u, **h) { |v| Rigor.dump_type(v) }) # row: dsp_over_limit
    Rigor.dump_type(k.one(u, **h) { |v| Rigor.dump_type(v) }) # row: dsp_unmatched
    Rigor.dump_type(k.vs(u)) # row: provenance_vs
    Rigor.dump_type(k.kvs(k: u)) # row: provenance_kvs
    Rigor.dump_type(k.vsb(u) {}) # row: provenance_vsb
    for a, *r in src.each3
      Rigor.dump_type(a) # row: for_rest_head
      Rigor.dump_type(r) # row: for_rest_tail
    end
    for b in src.each3
      Rigor.dump_type(b) # row: for_single
    end
    Rigor.dump_type(k.pos(1) { Rigor.dump_type(_1) }) # row: numbered
    Rigor.dump_type(k.pos(1) { Rigor.dump_type(it) }) # row: it_param
    Rigor.dump_type(k.pos(1, &src.pr)) # row: block_pass
    Rigor.dump_type(src.iface.pos(1) { |v| Rigor.dump_type(v) }) # row: interface_receiver
    Rigor.dump_type(K.cpos(1) { |v| Rigor.dump_type(v) }) # row: singleton_receiver
    Rigor.dump_type(1.step(10, 3).map { |v| Rigor.dump_type(v) }) # row: sequence_element
    Rigor.dump_type(k.kw(**h) { |v| Rigor.dump_type(v) }) # row: kw_nominal_hash
    Rigor.dump_type(k.opt(1)) # row: optional_block_none
    Rigor.dump_type(k.opt(u) { |v| Rigor.dump_type(v) }) # row: optional_block_union
    Rigor::Plugin::Base.node_rule(P2) { |node| Rigor.dump_type(node) } # row: class_keyed
    Rigor::Plugin::Base.node_rule(any) { |node| Rigor.dump_type(node) } # row: class_keyed_any
  end
end

class Incl
  include Mixin
end

class SubIO < IO; end
class Conv; end

class ConvSrc
  def to_ary = [1, 2]
end

# A conversion hook on a class of the core free list, and on an RBS ancestor of an RBS-only receiver.
class Regexp
  def to_ary = [1, 2]
end

class ConvBase
  def to_ary = [1, 2]
end

class W; end
class V; end
class Middle < Hash; end
class Leaf < Middle; end

class MyRule < Rigor::Plugin::Base; end

class Sigged
  extend T::Sig

  Rigor.dump_type(sig { void }) # row: extend_bridge
end

class SiggedEarly
  extend T::Sig

  def self.sig(*) = :mine

  Rigor.dump_type(sig { void }) # row: extend_bridge_early_def
end

class SiggedLate
  extend T::Sig

  Rigor.dump_type(sig { void }) # row: extend_bridge_late_def

  def self.sig(*) = :mine
end

module RuleHelpers
  def node_rule(*) = :helper
end

class MyRuleShadowed < Rigor::Plugin::Base
  extend RuleHelpers
end

class MyRuleRbsAhead < Rigor::Plugin::Base
  extend Mixin2
end

module MySig
  def sig(*) = :own
end

class SigStop
  extend T::Sig
  extend MySig

  Rigor.dump_type(sig { void }) # row: extend_owner_stop
end

class KTwin; end
class Gen; end
DataRow = Data.define(:a)
StructRow = Struct.new(:a)

class InclRet
  include Mixin
end

class InclDyn
  include Mixin

  class_eval("def made = 1", __FILE__, __LINE__)
end

class InclPatched
  include Mixin
end

class SubConv < Conv; end

class SubIODyn < IO
  class_eval("def made = 1", __FILE__, __LINE__)
end

class GenR
  def fm = []
end

class Folds; end
class W2; end
class W3; end

class MyRuleOverride < Rigor::Plugin::Base
  def self.node_rule(klass, &)
    Rigor.dump_type(klass) # row: def_declaration_bridge
    klass
  end

  def to_s(*)
    Rigor.dump_type(self) # row: def_declaration_object_surface
    ""
  end
end

module RuleHelpersAttr
  attr_reader :node_rule
end

class MyRuleAttr < Rigor::Plugin::Base
  extend RuleHelpersAttr
end

class FoldsR
  def sngr(*) = nil
end

class GenT; end
class Nm; end

def tdef(*) = nil

class MyRuleUnsettled < Rigor::Plugin::Base; end
MyRuleUnsettled.extend(RuleHelpers)

class Reach
  def reach(flag, any)
    src = Src.new
    k = K.new
    gen_early = src.gen
    u = src.int_or_str
    Rigor.dump_type(k.kn(k: u, j: 1)) # row: fall_through_kn
    Rigor.dump_type(1.step(10, by: (flag ? 1 : 2.0))) # row: fall_through_step
    conv_k_a, conv_k_b = k
    Rigor.dump_type([conv_k_a, conv_k_b]) # row: conv_rbs
    conv_c_a, conv_c_b = Conv.new
    Rigor.dump_type([conv_c_a, conv_c_b]) # row: conv_to_ary
    conv_o_a, conv_o_b = src.obj
    Rigor.dump_type([conv_o_a, conv_o_b]) # row: conv_object
    conv_i_a, conv_i_b = src.int
    Rigor.dump_type([conv_i_a, conv_i_b]) # row: conv_core
    conv_m_a, conv_m_b = src.mixin
    Rigor.dump_type([conv_m_a, conv_m_b]) # row: conv_module
    conv_s_a, conv_s_b = ConvSrc.new
    Rigor.dump_type([conv_s_a, conv_s_b]) # row: conv_project
    conv_r_a, conv_r_b = gen_early.re
    Rigor.dump_type([conv_r_a, conv_r_b]) # row: conv_core_hooked
    conv_a_a, conv_a_b = ConvKid.new
    Rigor.dump_type([conv_a_a, conv_a_b]) # row: conv_ancestor_source_hook
    conv_p_a, conv_p_b = ConvKid2.new
    Rigor.dump_type([conv_p_a, conv_p_b]) # row: conv_ancestor_pre_eval_hook
    Rigor.dump_type(Incl.new.mix(1) { |v| Rigor.dump_type(v) }) # row: mixin_block
    Rigor.dump_type(SubIO.new(1).each_line { |line| Rigor.dump_type(line) }) # row: core_block
    Rigor.dump_type(Leaf.new.key?(1)) # row: patched_ancestor
    MyRule.node_rule(P0) { |node| Rigor.dump_type(node) } # row: plugin_ancestor
    Rigor.dump_type(W.new(1)) # row: declared_new_self
    Rigor.dump_type(W.new("s")) # row: declared_new_array
    Rigor.dump_type(V.new("s")) # row: declared_new_tuple
    MyRuleShadowed.node_rule(P0) { |node| Rigor.dump_type(node) } # row: plugin_ancestor_project_ahead
    MyRuleRbsAhead.node_rule(P0) { |node| Rigor.dump_type(node) } # row: plugin_ancestor_rbs_ahead
    Rigor.dump_type((flag ? { a: 1 } : { a: "s" })[:a]) # row: shape_union_key
    Rigor.dump_type((flag ? [1] : ["s"]).first) # row: shape_union_first
    Rigor.dump_type((flag ? { a: { b: 1 } } : { a: { b: 2 } }).dig(:a, :b)) # row: shape_union_dig
    gen = src.gen
    Rigor.dump_type(src.iface.opt(1, &gen.maybe_pr)) # row: interface_nilable_block_pass
    Rigor.dump_type([1, "s"].frozen?) # row: receiver_tuple
    Rigor.dump_type({ a: 1 }.frozen?) # row: receiver_hash_shape
    Rigor.dump_type(DataRow.new(a: 1).frozen?) # row: receiver_data
    Rigor.dump_type(DataRow.frozen?) # row: receiver_data_class
    Rigor.dump_type(StructRow.new(1).frozen?) # row: receiver_struct
    Rigor.dump_type(StructRow.frozen?) # row: receiver_struct_class
    Rigor.dump_type(method(:puts).frozen?) # row: receiver_bound_method
    Rigor.dump_type(gen.nes.frozen?) # row: receiver_refined
    Rigor.dump_type(gen.pint.frozen?) # row: receiver_integer_range
    Rigor.dump_type(gen.kone(k: u)) # row: provenance_kone
    Rigor.dump_type(gen.rng(1..3)) # row: type_var_range
    Rigor.dump_type(gen.fm { |x| x > 1 ? x : nil }) # row: falsey_arms_union
    Rigor.dump_type(gen.fo { |x| x > 1 ? x : nil }) # row: falsey_arms_optional
    Rigor.dump_type(gen.bounded(1)) # row: type_var_bound
    Rigor.dump_type(src.ints.sum(0.0)) # row: sum_float_seed
    Rigor.dump_type((1..3).sum) # row: sum_range
    Rigor.dump_type(src.ints.sum(0.5)) # row: sum_float_literal
    Rigor.dump_type(src.ints.each.sum(1) { |x| x }) # row: sum_block
    Rigor.dump_type(src.ints.first) # row: optimistic_first
    Rigor.dump_type(src.sym_ints[:a]) # row: optimistic_hash_read
    twin = flag ? k : KTwin.new
    Rigor.dump_type(twin.pos(1) { |v| Rigor.dump_type(v) }) # row: union_receiver_agrees
    Rigor.dump_type(k.kw(k: k.mk_sealed(any)) { |v| Rigor.dump_type(v) }) # row: kw_facet
  end
  def reach_more(flag, any)
    src = Src.new
    k = K.new
    gen = src.gen
    folds = Folds.new
    unsealed = k.mk_unsealed(any)
    Rigor.dump_type(W2.new(1)) # row: declared_new_inferred
    Rigor.dump_type(src.ibox.get) # row: interface_generic
    Rigor.dump_type(K <=> K) # row: identity_spaceship_singleton
    Rigor.dump_type(InclRet.new.mixret) # row: mixin_returns_ancestry
    Rigor.dump_type(InclDyn.new.mix(1)) # row: mixin_dynamic_surface
    Rigor.dump_type(InclPatched.new.mix(1)) # row: mixin_patched
    Rigor.dump_type(SubConv.new.to_ary) # row: core_ancestor_not_core
    Rigor.dump_type(SubIODyn.new(1).each_line { |line| Rigor.dump_type(line) }) # row: core_ancestor_dynamic_surface
    MyRuleUnsettled.node_rule(P0) { |node| Rigor.dump_type(node) } # row: plugin_ancestor_unsettled
    Rigor.dump_type(k.kw(k: unsealed) { |v| Rigor.dump_type(v) }) # row: kw_dynamic_union
    Rigor.dump_type(src.floats.sum(1)) # row: sum_int_seed_floats
    Rigor.dump_type((1..3).sum(0.5)) # row: sum_range_float_seed
    Rigor.dump_type(src.ints.sum(1r)) # row: sum_rational_seed
    Rigor.dump_type(GenR.new.fm { |x| x > 1 ? x : nil }) # row: falsey_arms_redefined
    Rigor.dump_type(folds.fold(1.5) { |_x| 1 }) # row: fold_classes_differ
    Rigor.dump_type(folds.fold(*src.ints) { |x| x }) # row: fold_splat
    Rigor.dump_type(folds.fold_tail(1, 2) { |x| x }) # row: fold_trailing
    Rigor.dump_type(folds.fold_kw(1, k: 2) { |x| x }) # row: fold_keyword
    Rigor.dump_type(folds.fold_nested([1]) { |x| x }) # row: fold_nested
    Rigor.dump_type(folds.fold_opt { |x| x }) # row: fold_absent
    Rigor.dump_type(folds.fold_self(1) { 1 }) # row: fold_block_self
    Rigor.dump_type(folds.fold(gen.pint) { |x| x }) # row: fold_integer_range
    Rigor.dump_type(folds.fold(gen.nes) { |_x| "a" }) # row: fold_refined
    Rigor.dump_type(folds.fold(k) { |_x| k }) # row: fold_open_class
    Rigor.dump_type(k.sng(Class.new { def x = 1 })) # row: singleton_class_factory
    Rigor.dump_type(folds.sng2(P2, P3) { |v| Rigor.dump_type(v) }) # row: singleton_twice
    Rigor.dump_type(folds.rng_pair(1..3)) # row: range_pair
    Rigor.dump_type(folds.rng_pair(src.ints.first..src.ints.last)) # row: range_nominal
    Rigor.dump_type(folds.rng_pair(flag ? 1..2 : "a".."b")) # row: range_union
    vtwin = flag ? k : KTwin.new
    Rigor.dump_type(vtwin.vary { |v, _w| Rigor.dump_type(v) }) # row: union_receiver_varying
  end
  def reach_arms(flag, any)
    src = Src.new
    k = K.new
    gen = src.gen
    folds = Folds.new
    u = src.int_or_str
    xs = src.ints
    bi = src.box_int
    sealed = k.mk_sealed(any)
    Rigor.dump_type(src.iface.two(&gen.maybe_pr)) # row: interface_nilable_disagree
    MyRuleAttr.node_rule(P0) { |node| Rigor.dump_type(node) } # row: plugin_ancestor_attr_ahead
    Rigor.dump_type(k.kw4(a: u, b: u, c: u, d: u) { |v| Rigor.dump_type(v) }) # row: kw_over_limit
    Rigor.dump_type(k.pos4(u, u, u, u) { |v| Rigor.dump_type(v) }) # row: pos_over_limit
    Rigor.dump_type(k.pos(src.int_or_sym) { |v| Rigor.dump_type(v) }) # row: pos_union_untaken
    Rigor.dump_type(k.agr(u) { |v| Rigor.dump_type(v) }) # row: pos_union_agree
    f = src.int_or_float
    Rigor.dump_type(k.num4(f, f, f, f) { |v| Rigor.dump_type(v) }) # row: num_over_limit
    Rigor.dump_type(xs.sum) # row: sum_no_seed
    Rigor.dump_type(xs.sum(1.0)) # row: sum_float_over_ints
    Rigor.dump_type(src.floats.sum(1r)) # row: sum_rational_over_floats
    Rigor.dump_type(folds.fold_post(1, 2) { |x| x }) # row: fold_post
    Rigor.dump_type(folds.fold_rest(1) { |x| x }) # row: fold_rest
    Rigor.dump_type(folds.fold_two(1) { |x| x }) # row: fold_second_absent
    Rigor.dump_type(folds.sngm(P0, 1) { |v| Rigor.dump_type(v) }) # row: singleton_concrete
    Rigor.dump_type(folds.sngns(Rigor::Plugin::Base, 1)) # row: singleton_namespaced
    Rigor.dump_type(k.sng(P2.tap {})) # row: singleton_block_argument
    Rigor.dump_type(k.sng(::Class.new {})) # row: singleton_rooted_factory
    Rigor.dump_type(bi.mixt(1, "s")) # row: type_var_class_param
    Rigor.dump_type(folds.rngi(1..2, "s")) # row: range_concrete_param
    Rigor.dump_type(bi.rngt(1..2, "s")) # row: range_class_param
    Rigor.dump_type(folds.rng_pair(xs)) # row: range_not_range
    Rigor.dump_type(folds.rng_pair(src.range_mixed)) # row: range_union_element
    Rigor.dump_type(folds.rng_pair(src.range_lit)) # row: range_literal_element
    Rigor.dump_type(folds.tdef(1)) # row: type_var_top_level_def
    Rigor.dump_type(GenT.new.fmt { |x| x > 1 ? x : true }) # row: falsey_arms_true
    Rigor.dump_type(k.blk("s") { |v| Rigor.dump_type(v) }) # row: probe_no_match
    Rigor.dump_type(FoldsR.new.sngr(P2) { |v| Rigor.dump_type(v) }) # row: singleton_redefined
    Rigor.dump_type(k.kwp(*xs, k: 1) { |v| Rigor.dump_type(v) }) # row: kw_splat
    Rigor.dump_type(k.kwp(sealed, k: u) { |v| Rigor.dump_type(v) }) # row: kw_union_faceted_positional
    Rigor.dump_type(xs.each.sum { |x| x }) # row: sum_enum_no_seed
    Rigor.dump_type(xs.each.sum(1.0) { |x| x }) # row: sum_enum_float_seed
    Rigor.dump_type(xs.each.sum(1) { |_x| 1.5 }) # row: sum_enum_float_member
    Rigor.dump_type(src.strs.each.sum("") { |s| s }) # row: sum_enum_unranked
    Rigor.dump_type(xs.each.sum(1r)) # row: sum_enum_rational_no_block
    Rigor.dump_type(xs.each.sum(k) { |_x| k }) # row: sum_enum_open_member
    Rigor.dump_type(folds.fold(gen.ffloat) { |x| x }) # row: fold_float_range
    Rigor.dump_type(DataRow.members) # row: receiver_data_class_members
    Rigor.dump_type(StructRow.members) # row: receiver_struct_class_members
    Rigor.dump_type(folds.ibound(src.ibox)) # row: type_var_interface_bound
    Rigor.dump_type(k.sng(Rigor::Plugin::Base.new {})) # row: singleton_nested_factory
    Rigor.dump_type(xs.each.sum(1.0)) # row: sum_enum_float_seed_no_block
    Rigor.dump_type(xs.each.sum(1r) { |x| x }) # row: sum_enum_rational_seed
    Rigor.dump_type(k.opt("s", &gen.maybe_pr)) # row: probe_no_match_block_pass
    Rigor.dump_type(k.blk(:sym) { |v| Rigor.dump_type(v) }) # row: probe_no_match_symbol
    Rigor.dump_type(xs.each.sum(0, 1)) # row: sum_enum_two_seeds
    Rigor.dump_type(k.ib(Nm) { |v| Rigor.dump_type(v) }) # row: type_var_interface_bound_singleton
    Rigor.dump_type(folds.opt_t(1)) # row: type_var_optional_skipped
    Rigor.dump_type(folds.opt_t("s", 1)) # row: type_var_optional_filled
    Rigor.dump_type(folds.rest_t(1, "s")) # row: type_var_trailing
    Rigor.dump_type(k.vt(1, *xs)) # row: type_var_splat
    Rigor.dump_type(k.vt(1)) # row: type_var_arity
    folds.opt_class(P2) { |v| Rigor.dump_type(v) } # row: singleton_optional_skipped
    Rigor.dump_type(flag) # row: reach_arms_guard
    Rigor.dump_type(W3.new) # row: declared_new_override
    Rigor.dump_type(src.ibox.label) # row: interface_return_override
    Rigor.dump_type(folds.rest_v(1)) # row: type_var_named_in_rest
    Rigor.dump_type(k.vt(any, 1)) # row: type_var_unread_positional
  end
end
