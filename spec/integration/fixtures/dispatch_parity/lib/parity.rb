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
