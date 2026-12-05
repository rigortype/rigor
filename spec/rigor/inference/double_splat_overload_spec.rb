# frozen_string_literal: true

require "spec_helper"

# Issues #3651, #3710 and #3711. A method that declares no keywords takes nothing from an empty `**` hash and one
# positional `Hash` from a non-empty one, so overload selection reads the call both ways unless the hash says which.
RSpec.describe "overload selection over a trailing ** hash", type: :runner do
  let(:rbs) do
    <<~RBS
      class SplatProbe
        def two: (Integer) -> :one
               | (Integer, Hash[Symbol, Integer]) -> :two

        def only: (Integer) -> :int
                | (String) -> :str

        def tail: (Integer) -> :bare
                | (Integer, Integer) -> :pair

        def kw: (Integer) -> :none
              | (Integer, ?k: Integer) -> :kw

        def blk: (Integer) { (Integer) -> void } -> :int
               | (String) { (String) -> void } -> :str

        def each_form: (Integer) { (Integer) -> void } -> void
                     | (Integer, Hash[Symbol, Integer]) { (String) -> void } -> void
      end
    RBS
  end

  def dumped_types(body)
    source = <<~RUBY
      require "rigor/testing"
      include Rigor::Testing
      def probe(opts)
        r = SplatProbe.new
      #{body}
      end
    RUBY
    result = analyze(source, sig: { "splat_probe.rbs" => rbs })
    result.diagnostics.filter_map { |d| d.message.delete_prefix("dump_type: ") if d.message.start_with?("dump_type") }
  end

  it "reads a Float seed of Enumerator#sum past a ** hash no second parameter can take (#3651)" do
    # Runtime: 3.0 for an empty `opts`; a non-empty one raises ArgumentError.
    expect(dumped_types("dump_type([1, 2].each.sum(0.0, **opts))")).to eq(["Float"])
  end

  it "selects by the other arguments when no overload takes the hash" do
    expect(dumped_types('dump_type(r.only("s", **opts))')).to eq([":str"])
  end

  it "joins both readings when an overload has room for the hash (#3710)" do
    expect(dumped_types("dump_type(r.two(1, **opts))")).to eq(["Dynamic[:one | :two]"])
    expect(dumped_types("empty = {}\ndump_type(r.two(1, **empty))")).to eq(["Dynamic[:one | :two]"])
  end

  it "passes nothing for a literal empty splat" do
    expect(dumped_types("dump_type(r.two(1, **{}))")).to eq([":one"])
  end

  it "passes the hash when its shape has a required key" do
    expect(dumped_types("full = { a: 1 }\ndump_type(r.two(1, **full))")).to eq([":two"])
  end

  it "leaves a reading no overload takes out of the join" do
    # A Hash is no Integer, so only the empty reading answers.
    expect(dumped_types("dump_type(r.tail(1, **opts))")).to eq([":bare"])
  end

  it "distributes a union argument within a reading" do
    expect(dumped_types('dump_type(r.only(opts ? 1 : "s", **opts))')).to eq([":int | :str"])
  end

  it "leaves a method that declares keywords to the keyword rules" do
    expect(dumped_types("dump_type(r.kw(1, **opts))")).to eq([":kw"])
  end

  it "binds block parameters past the hash (#3711)" do
    expect(dumped_types('r.blk("s", **opts) { |v| dump_type(v) }')).to eq(["String"])
  end

  it "binds no block parameter where the two readings disagree" do
    expect(dumped_types("r.each_form(1, **opts) { |v| dump_type(v) }")).to eq(["Dynamic[top]"])
  end
end
