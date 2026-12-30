# frozen_string_literal: true

require "spec_helper"

# The marks a value computed from a stale one carries (`Scope#report_doubts`): what each write form does to one, where a
# read finds one, and that only a reporting reader does. What sets a slot's mark is
# spec/rigor/inference/slot_narrowing_escape_spec.rb's.
RSpec.describe Rigor::Inference::ReportDoubt do
  let(:slot) { %i[local h k] }

  # The scope a read of `seen` is typed in, for a body run from a marked `y` and a marked slot `h[:k]`.
  def scope_at_probe(source, marks: [%i[local y], slot])
    type = Rigor::Type::Combinator
    root = Prism.parse("y = h = seen = nil\n#{source}\n").value
    entry = Rigor::Scope.empty
    statements = root.statements.body.drop(1)
    entry = entry.with_local(:y, type.constant_of(0)).with_local(:seen, type.constant_of(nil))
                 .with_local(:h, type.nominal_of("Hash", type_args: [type.untyped, type.untyped]))
                 .with_indexed_narrowing(:local, :h, :k, type.constant_of(0))
    entry = marks.reduce(entry) { |scope, ref| scope.with_report_doubt(ref) }
    found = nil
    on_enter = lambda do |node, scope|
      found = scope if node.is_a?(Prism::LocalVariableReadNode) && node.name == :seen
    end
    statements.reduce(entry) do |scope, statement|
      Rigor::Inference::StatementEvaluator.new(scope: scope, on_enter: on_enter).evaluate(statement).last
    end
    found
  end

  def marked_at_probe?(source, ref = %i[local y], **) = scope_at_probe(source, **).report_doubts.key?(ref)

  # One example a form: the write replaces the value, so the mark it had is gone.
  {
    "a plain write" => "y = 1\nseen",
    "a write in a condition" => "if (y = 1) then seen end",
    "a multiple assignment" => "y, _z = 1, 2\nseen",
    "a nested target" => "(y, _z), _w = [1, 2], 3\nseen",
    "a one-line pattern" => "1 => y\nseen",
    "a `case` pattern" => "case 1\nin Integer => y then seen\nend",
    "a `rescue` reference" => "begin\n  raise\nrescue => y\n  seen\nend",
    "a `for` index" => "for y in [1, 2]\n  seen\nend",
    "a block parameter that shadows" => "[1].each { |y| seen }",
    "both arms of a branch" => "if foo then y = 1 else y = 2 end\nseen",
    "a loop only its `break` leaves" => "while true\n  y = 1\n  break\nend\nseen"
  }.each do |form, source|
    it "drops the mark at #{form}" do
      expect(marked_at_probe?("seen")).to be(true)
      expect(marked_at_probe?(source)).to be(false)
    end
  end

  # The write may not have run where the read runs. The mark a clear in the sweep over the statement would lose.
  {
    "a branch" => "y = 1 if foo\nseen",
    "an operand" => "foo && (y = 1)\nseen",
    "a loop body" => "while foo do y = 1 end\nseen",
    "an endless loop that may leave first" => "while true\n  break if foo\n  y = 1\nend\nseen",
    "a block" => "foo { y = 1 }\nseen",
    "a block of an iterator" => "[1].each { y = 1 }\nseen",
    "a lambda body" => "l = -> { y = 1 }\nseen",
    "a `begin` body that may raise first" => "begin\n  foo\n  y = 1\nrescue\n  nil\nend\nseen",
    "a multiple assignment in a branch" => "(y, _z = 1, 2) if foo\nseen"
  }.each do |form, source|
    it "keeps the mark past a plain write nested in #{form}" do
      expect(marked_at_probe?(source)).to be(true)
    end
  end

  # The value comes from the old one, or may be it. Without the mark `y = h[:k]; y += 1; puts "x" if y == 2` is reported
  # on a slot that holds 1.
  ["y += 1", "y ||= 1", "y &&= 1", "y = y"].each do |write|
    it "keeps the mark at `#{write}`" do
      expect(marked_at_probe?("#{write}\nseen")).to be(true)
    end
  end

  # The other direction: a write of a doubtful value marks what it binds.
  ["y = h[:k]", "y = [h[:k]].first", "y, _z = h[:k], 1", "h[:k] => y", "y ||= h[:k]", "y = (h[:k] ||= 1)",
   "for y in [h[:k]] do end", "[1].each { y = h[:k] }"].each do |write|
    it "marks the variable `#{write}` binds" do
      expect(marked_at_probe?("#{write}\nseen", marks: [slot])).to be(true)
      expect(marked_at_probe?("#{write}\nseen", marks: [])).to be(false)
    end
  end

  it "marks an instance variable, and drops its mark, as a local's" do
    expect(marked_at_probe?("@y = h[:k]\nseen", %i[ivar @y])).to be(true)
    expect(marked_at_probe?("@y = h[:k]\n@y = 1\nseen", %i[ivar @y])).to be(false)
    expect(marked_at_probe?("@y = h[:k]\ny = @y\nseen", marks: [slot])).to be(true)
  end

  it "keeps a slot's mark at a compound write of it, and drops it where the slot is stored fresh" do
    ["h[:k] += 1", "h[:k] ||= 1", "h[:k] &&= 1"].each do |write|
      expect(marked_at_probe?("#{write}\nseen", slot)).to be(true)
    end
    expect(marked_at_probe?("h = {}\nh[:k] ||= 1\nseen", slot)).to be(false)
    expect(marked_at_probe?("h[:k] ||= y\nseen", slot, marks: [%i[local y]])).to be(true)
  end

  it "reads a slot's mark only beside the slot's narrowing" do
    read = Prism.parse("h = 1; h[:k]").value.statements.body.last
    scope = scope_at_probe("seen")
    expect(described_class.doubtful?(read, scope)).to be(true)
    expect(described_class.doubtful?(read, scope.without_indexed_narrowing(:local, :h, :k))).to be(false)
  end

  it "keeps a mark either arm of a join holds" do
    marked = scope_at_probe("seen", marks: [%i[local y]])
    plain = scope_at_probe("seen", marks: [])
    expect(marked.join(plain).report_doubts.keys).to eq([%i[local y]])
    expect(plain.join(marked).report_doubts.keys).to eq([%i[local y]])
  end

  # Narrowing a marked value rebinds it to a fragment of its type; the value is the one it held (#4255).
  {
    "a `case … in` body" => "case y\nin :a then seen\nend",
    "a later clause" => "case y\nin :zzz then nil\nin :a then seen\nend",
    "an `expr in pattern` condition" => "if y in :a then seen end",
    "its failing edge" => "return if y in 0\nseen"
  }.each do |form, narrowing|
    it "keeps the mark where a literal pattern narrows the value, in #{form}" do
      scope = scope_at_probe("y = foo ? :a : h[:k]\n#{narrowing}", marks: [slot])
      expect(scope.local(:y)).to eq(Rigor::Type::Combinator.constant_of(:a))
      expect(scope.report_doubts.key?(%i[local y])).to be(true)
    end
  end

  it "is asked by a reader that reports, and by no other" do
    gate = Rigor::Inference::CertaintyGate
    node = Prism.parse("y = 1; y").value.statements.body.last
    scope = scope_at_probe("seen")
    expect(gate.doubtful?(node, scope, declines_on: :report)).to be(true)
    %i[carrier any_doubt].each { |doubt| expect(gate.doubtful?(node, scope, declines_on: doubt)).to be(false) }
    expect(gate.doubtful?(node, scope.without_report_doubt(%i[local y]), declines_on: :report)).to be(false)

    root = File.expand_path("../../..", __dir__)
    asking = Dir.glob("lib/**/*.rb", base: root).select do |path|
      File.readlines(File.join(root, path)).any? { |line| line.include?("declines_on: :report") && !line.include?("#") }
    end
    expect(asking).to contain_exactly("lib/rigor/analysis/check_rules/always_truthy_condition_collector.rb",
                                      "lib/rigor/analysis/check_rules/unreachable_clause_collector.rb")
  end
end
