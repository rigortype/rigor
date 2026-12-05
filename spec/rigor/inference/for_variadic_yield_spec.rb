# frozen_string_literal: true

require "spec_helper"
require "prism"
require "tmpdir"
require "fileutils"

# Issue #3265 — a multi-target or splat `for` index over an `each` whose block receives a varying number of values
# (`{ (Symbol, *Integer) -> void }`). `for a, *s in e` assigns the received values as `a, *s = values`, so
# `yield :s, 1, 2` binds `s = [1, 2]`. Rigor typed the values as the closed tuple of the required positionals,
# `[Symbol]`, and bound `s` to `[]`.
RSpec.describe "a `for` index over a block that receives a varying number of values (#3265)" do
  around do |example|
    Dir.mktmpdir("rigor-for-variadic-yield-") { |dir| Dir.chdir(dir) { example.run } }
  end

  let(:t) { Rigor::Type::Combinator }
  let(:prefix) { "class K; def each = yield(:s, 1, 2); end\nk = K.new\n" }
  let(:ints) { t.nominal_of("Array", type_args: [t.nominal_of("Integer")]) }

  def post_scope(source, rbs: nil)
    if rbs
      FileUtils.mkdir_p("sig")
      File.write("sig/k.rbs", rbs)
    end
    environment = Rigor::Environment.for_project(signature_paths: rbs ? ["sig"] : [])
    Rigor::Scope.empty(environment: environment).evaluate(Prism.parse(source).value).last
  end

  # The index is nil-injected through the zero-iteration join, so it stays visible after the loop as
  # `binding | nil`; the members other than `nil` are the binding.
  def bound(source, name, rbs: nil)
    type = post_scope(source, rbs: rbs).local(name)
    members = type.is_a?(Rigor::Type::Union) ? type.members : [type]
    members.reject { |member| member == t.constant_of(nil) }
  end

  def rbs_for(block) = "class K\n  def each: () { #{block} -> void } -> void\nend\n"

  describe "a required positional and a rest" do
    let(:rbs) { rbs_for("(Symbol, *Integer)") }

    it "binds the rest of `for a, *s` to Array of the rest's type" do
      source = "#{prefix}for a, *s in k; end"
      expect(bound(source, :a, rbs: rbs)).to eq([t.nominal_of("Symbol")])
      expect(bound(source, :s, rbs: rbs)).to eq([ints])
    end

    # `yield :s` binds `b = nil`, `yield :s, 1` binds `b = 1`: the slot past the required positional is not known.
    it "binds a front slot past the required positionals to Dynamic[top]" do
      source = "#{prefix}for a, b, *s in k; end"
      expect(bound(source, :b, rbs: rbs)).to eq([t.untyped])
      expect(bound(source, :s, rbs: rbs)).to eq([ints])
    end

    it "binds a splat index to Array of every positional's type" do
      expect(bound("#{prefix}for *s in k; end", :s, rbs: rbs))
        .to eq([t.nominal_of("Array", type_args: [t.union(t.nominal_of("Symbol"), t.nominal_of("Integer"))])])
    end

    # The nested target reads the Dynamic[top] slot past the required positional, as the block form does.
    it "binds a nested target past the required positionals to Dynamic[top]" do
      source = "#{prefix}for a, (b, *c) in k; end"
      expect(bound(source, :b, rbs: rbs)).to eq([t.untyped])
      expect(bound(source, :c, rbs: rbs)).to eq([t.untyped])
    end
  end

  it "binds a back slot to the trailing positional" do
    source = "class K; def each = yield(:s, 1, 'z'); end\nk = K.new\nfor a, *s, z in k; end"
    rbs = rbs_for("(Symbol, *Integer, String)")
    expect(bound(source, :z, rbs: rbs)).to eq([t.nominal_of("String")])
    expect(bound(source, :s, rbs: rbs))
      .to eq([t.nominal_of("Array", type_args: [t.union(t.nominal_of("Integer"), t.nominal_of("String"))])])
  end

  # `yield :s` binds `b = nil`; the closed tuple `[Symbol, Integer]` bound `b` to `Integer`.
  it "binds the slot of an optional positional to Dynamic[top]" do
    expect(bound("#{prefix}for a, b in k; end", :b, rbs: rbs_for("(Symbol, ?Integer)"))).to eq([t.untyped])
  end

  # A block that may receive one value destructures it when it is an array: `yield [1, 2]` binds `a = 1`.
  it "floors every slot when the one value it may receive has to_ary" do
    source = "#{prefix}for a, *s in k; end"
    rbs = rbs_for("(Array[Integer], *Integer)")
    expect(bound(source, :a, rbs: rbs)).to eq([t.untyped])
    expect(bound(source, :s, rbs: rbs)).to eq([t.untyped])
  end

  # `yield :s, "z"` binds `b = "z"`, `s = []`, `z = nil`: the back slot reaches the trailing positional only when
  # every value list is long enough to keep it apart from the fronts.
  it "binds a back slot a short value list may leave empty to Dynamic[top]" do
    source = "class K; def each = yield(:s, 'z'); end\nk = K.new\nfor a, b, *s, z in k; end"
    expect(bound(source, :z, rbs: rbs_for("(Symbol, *Integer, String)"))).to eq([t.untyped])
  end

  # `for a, *h[:k] in k` stores `[1, 2]` into `h[:k]`, so the literal's `0` must not survive the loop.
  it "widens the receiver of an index-target rest" do
    source = "#{prefix}h = { k: 0 }\nfor a, *h[:k] in k; end\nv = h[:k]"
    expect(bound(source, :v, rbs: rbs_for("(Symbol, *Integer)"))).not_to eq([t.constant_of(0)])
  end

  # A keyword reaches the index as a trailing positional Hash: `yield :s, 1, k: "x"` binds `s = [1, {k: "x"}]`, and
  # `yield :s, k: "x"` binds `for a, b` to `b = {k: "x"}`. No positional slot states it, so the index floors.
  describe "a block that declares a keyword" do
    {
      "a required keyword" => "(Symbol, *Integer, k: String)",
      "an optional keyword" => "(Symbol, *Integer, ?k: String)",
      "a keyword rest" => "(Symbol, *Integer, **String)"
    }.each do |label, block|
      it "binds every slot of `for a, *s` to Dynamic[top] for #{label}" do
        source = "#{prefix}for a, *s in k; end"
        expect(bound(source, :a, rbs: rbs_for(block))).to eq([t.untyped])
        expect(bound(source, :s, rbs: rbs_for(block))).to eq([t.untyped])
      end
    end

    # Issue #3485 — `yield k: "x"` binds a single target to `{k: "x"}` when the one positional is optional.
    it "binds a single target that may receive the keyword Hash to Dynamic[top]" do
      source = "class K; def each = yield(k: 'x'); end\nk = K.new\nfor a in k; end"
      expect(bound(source, :a, rbs: rbs_for("(?Integer, k: String)"))).to eq([t.untyped])
    end

    it "keeps a single target over a required positional" do
      source = "class K; def each = yield(1, k: 'x'); end\nk = K.new\nfor a in k; end"
      expect(bound(source, :a, rbs: rbs_for("(Integer, ?Integer, k: String)"))).to eq([t.nominal_of("Integer")])
    end

    it "binds every slot of a fixed-arity `for a, b` to Dynamic[top]" do
      source = "#{prefix}for a, b in k; end"
      rbs = rbs_for("(Symbol, k: String)")
      expect(bound(source, :a, rbs: rbs)).to eq([t.untyped])
      expect(bound(source, :b, rbs: rbs)).to eq([t.untyped])
    end
  end

  # Guard (#3265 does not change it): a block that receives one array auto-splats it.
  it "still destructures the one array a fixed-arity block receives" do
    source = "#{prefix}for a, *s in k; end"
    rbs = rbs_for("(Array[Integer])")
    expect(bound(source, :a, rbs: rbs)).to eq([t.nominal_of("Integer")])
    expect(bound(source, :s, rbs: rbs)).to eq([ints])
  end

  # Guard (#3265 does not change it): a literal collection's element is its own tuple.
  it "still binds the rest to a tuple element's tail" do
    expect(bound("for a, *s in [[:s, 1, 2]]; end", :s))
      .to eq([t.tuple_of(t.constant_of(1), t.constant_of(2))])
  end
end
