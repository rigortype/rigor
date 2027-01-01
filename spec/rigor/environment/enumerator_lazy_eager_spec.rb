# frozen_string_literal: true

require "tmpdir"

# Issue #4111 — rbs 3.x declares no `Enumerator::Lazy#eager`, so a correct `lazy.eager` was reported as undefined
# there. `data/core_overlay/enumerator.rbs` declares it on a module the class includes; rbs 4.x's own declaration wins.
#
# Lives under `spec/rigor/environment` so CI's `rbs-compat` matrix runs it on both `rbs 3.x` and `rbs 4.x`.
RSpec.describe "Enumerator::Lazy#eager on every rbs line (#4111)", type: :runner do
  def dumps(result)
    result.diagnostics.filter_map { |d| d.message.delete_prefix("dump_type: ") if d.message.start_with?("dump_type") }
  end

  def errors(result)
    result.diagnostics.select(&:error?).map { |d| "#{d.qualified_rule}: #{d.message}" }
  end

  it "answers a plain Enumerator, whose own calls are eager" do
    result = analyze(<<~RUBY)
      require "rigor/testing"
      include Rigor::Testing

      lazy = [1, 2, 3].lazy
      dump_type(lazy.eager)
      dump_type(lazy.map { |x| x.to_s }.eager)
      dump_type(lazy.eager.map { |x| x * 2 })
      lazy.eager.map { |x| x * 2 }.push(1)
    RUBY
    expect(dumps(result)).to match(
      [start_with("Enumerator[1 | 2 | 3"), start_with("Enumerator["), "Array[2 | 4 | 6]"]
    )
    expect(errors(result)).to be_empty
  end

  it "still reports a wrong call on it and a misspelled one" do
    expect(errors(analyze("[1].lazy.eager(1)\n[1].lazy.eagerr\n"))).to match(
      [start_with("call.wrong-arity"), start_with("call.undefined-method: undefined method `eagerr'")]
    )
  end

  it "declares eager once, from rbs itself where rbs declares it" do
    method = Rigor::Environment::RbsLoader.new(libraries: []).instance_definition("Enumerator::Lazy").methods[:eager]
    files = method.defs.map { |d| d.member.location.buffer.name.to_s }
    upstream = Gem::Version.new(RBS::VERSION) >= Gem::Version.new("4.0")
    expect(files).to contain_exactly(
      upstream ? a_string_matching(%r{/rbs-[^/]+/core/enumerator\.rbs\z}) : end_with("/core_overlay/enumerator.rbs")
    )
  end

  it "lets a project's own declaration of eager stand on rbs 3.x",
     unless: Gem::Version.new(RBS::VERSION) >= Gem::Version.new("4.0") do
    signature = "class Enumerator::Lazy[out Elem, out Return = void]\n  def eager: () -> Array[Elem]\nend\n"
    result = analyze(<<~RUBY, sig: { "lazy.rbs" => signature })
      require "rigor/testing"
      include Rigor::Testing
      dump_type([1, 2].lazy.eager)
      dump_type([1, 2].lazy.map { |x| x + 1 })
    RUBY
    expect(dumps(result)).to eq(["Array[1 | 2]", "Enumerator::Lazy[2 | 3]"])
  end
end
