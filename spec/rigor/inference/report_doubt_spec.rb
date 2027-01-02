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
    entry = marked(entry, marks)
    found = nil
    on_enter = lambda do |node, scope|
      found = scope if node.is_a?(Prism::LocalVariableReadNode) && node.name == :seen
    end
    statements.reduce(entry) do |scope, statement|
      Rigor::Inference::StatementEvaluator.new(scope: scope, on_enter: on_enter).evaluate(statement).last
    end
    found
  end

  # `marks` is a list of refs, or a Hash from ref to reasons.
  def marked(scope, marks)
    marks = marks.to_h { |ref| [ref, []] } unless marks.is_a?(Hash)
    marks.reduce(scope) { |acc, (ref, reasons)| acc.with_report_doubt(ref, *reasons) }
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

  { "a class variable" => %i[cvar @@y], "a global" => %i[global $y] }.each do |kind, (ref_kind, name)|
    ["N = h[:k]", "N, _z = h[:k], 1", "N ||= h[:k]", "N &&= h[:k]", "N += h[:k]"].each do |form|
      it "marks #{kind} at `#{form.sub('N', name.to_s)}`, and drops its mark at a plain write" do
        write = form.sub("N", name.to_s)
        expect(marked_at_probe?("#{name} = 1\n#{write}\nseen", [ref_kind, name])).to be(true)
        expect(marked_at_probe?("#{name} = 1\n#{write}\n#{name} = 1\nseen", [ref_kind, name])).to be(false)
      end
    end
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

  it "reads a reader's and a constant's mark only beside the narrowing, and a reader's only for a bare call" do
    one = Rigor::Type::Combinator.constant_of(1)
    marked = Rigor::Scope.empty.with_report_doubt(%i[chain local o r]).with_report_doubt([:constant, "A::B"])
    narrowed = marked.with_method_chain_narrowing(:local, :o, :r, one).with_constant_narrowing("A::B", one, nil)
    asked = lambda do |source, scope|
      described_class.doubtful?(Prism.parse("o = 1\n#{source}").value.statements.body.last, scope)
    end
    ["o.r", "A::B"].each do |read|
      expect(asked.call(read, narrowed)).to be(true)
      expect(asked.call(read, marked)).to be(false)
    end
    ["o.r(1)", "o.r { 1 }", "o.s", "A::C"].each { |read| expect(asked.call(read, narrowed)).to be(false) }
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

  it "keeps the mark where a `nil` pattern takes `nil` out of a wider type" do
    scope = scope_at_probe(<<~'RUBY', marks: [slot])
      y = foo ? "a#{foo}" : (foo ? nil : h[:k])
      return if y in nil
      seen
    RUBY
    expect(scope.local(:y).describe).not_to include("nil")
    expect(scope.report_doubts.key?(%i[local y])).to be(true)
  end

  { "global" => %i[global $y], "class variable" => %i[cvar @@y] }.each do |kind_name, ref|
    it "drops a #{kind_name}'s mark at a plain write or a target of it, and keeps it at a compound one" do
      name = ref.last
      expect(marked_at_probe?("seen", ref, marks: [ref])).to be(true)
      ["#{name} = 1", "#{name}, _z = 1, 2"].each do |write|
        expect(marked_at_probe?("#{write}\nseen", ref, marks: [ref])).to be(false)
      end
      ["#{name} += 1", "#{name} ||= 1", "#{name} &&= 1", "#{name} = 1 if foo"].each do |write|
        expect(marked_at_probe?("#{write}\nseen", ref, marks: [ref])).to be(true)
      end
    end

    it "carries a #{kind_name}'s mark to what is bound from it" do
      name = ref.last
      expect(marked_at_probe?("y = #{name}\nseen", marks: [ref])).to be(true)
      expect(marked_at_probe?("#{name} = h[:k]\nseen", ref, marks: [slot])).to be(true)
      expect(marked_at_probe?("#{name} ||= h[:k]\nseen", ref, marks: [slot])).to be(true)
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

  # A mark's reasons, which `DECLINING_RULES` turns into the rules that stay silent beyond the `:report` readers.
  describe "the reasons of a mark" do
    let(:local) { %i[local y] }

    def reasons_at_probe(source, marks:, ref: %i[local y])
      scope_at_probe(source, marks: marks).report_doubts[ref]&.to_a
    end

    it "adds a reason to the ones a mark has" do
      scope = Rigor::Scope.empty.with_report_doubt(local)
      expect(scope.report_doubts[local].to_a).to eq([])
      twice = scope.with_report_doubt(local, :redo).with_report_doubt(local, :other).with_report_doubt(local)
      expect(twice.report_doubts[local]).to contain_exactly(:redo, :other)
      expect(twice.with_report_doubt(local, :redo)).to equal(twice)
    end

    it "unites them at a join, in either order, and at a raise edge" do
      empty = Rigor::Scope.empty
      redo_mark = empty.with_report_doubt(local, :redo)
      other = empty.with_report_doubt(local, :other)
      [redo_mark.join(other), other.join(redo_mark), redo_mark.send(:join_raise_marks, other)].each do |joined|
        expect(joined.report_doubts[local]).to contain_exactly(:redo, :other)
      end
      expect(redo_mark.join(empty.with_report_doubt(local)).report_doubts[local]).to contain_exactly(:redo)
      expect(empty.join(redo_mark).report_doubts[local]).to contain_exactly(:redo)
    end

    it "takes those of every mark a written value is computed from" do
      marks = { slot => [:other], local => [:redo] }
      expect(reasons_at_probe("z = [y, h[:k]]\nseen", marks: marks, ref: %i[local z])).to contain_exactly(:redo, :other)
      expect(reasons_at_probe("z, _w = y, 1\nseen", marks: marks, ref: %i[local z])).to contain_exactly(:redo)
    end

    it "replaces them at a write that replaces the value" do
      marks = { slot => [], local => [:redo] }
      expect(reasons_at_probe("y = 1\nseen", marks: marks)).to be_nil
      ["y = h[:k]", "y, _z = h[:k], 1", "h[:k] => y"].each do |write|
        expect(reasons_at_probe("#{write}\nseen", marks: marks)).to eq([]), write
      end
    end

    it "keeps them at a write that keeps the old value, or may not run" do
      marks = { slot => [:other], local => [:redo] }
      ["y += h[:k]", "y ||= h[:k]", "[1].each { y = h[:k] }", "foo && (y = h[:k])"].each do |write|
        expect(reasons_at_probe("#{write}\nseen", marks: marks)).to contain_exactly(:redo, :other), write
      end
      ["y += 1", "[1].each { y = 1 }"].each do |write|
        expect(reasons_at_probe("#{write}\nseen", marks: marks)).to contain_exactly(:redo), write
      end
    end

    it "gives a slot stored fresh the reasons of what is stored" do
      marks = { slot => [:other], local => [:redo] }
      expect(reasons_at_probe("h = {}\nh[:k] ||= y\nseen", marks: marks, ref: slot)).to contain_exactly(:redo)
      expect(reasons_at_probe("h[:k] ||= y\nseen", marks: marks, ref: slot)).to contain_exactly(:redo, :other)
    end

    it "keeps those of the arm an endless loop leaves by" do
      marks = { local => [:redo] }
      expect(reasons_at_probe("while true\n  break if foo\n  y = 1\nend\nseen", marks: marks)).to contain_exactly(:redo)
    end

    it "drops the old ones past an endless loop whose every arm bound the name" do
      empty = Rigor::Scope.empty.with_local(:y, Rigor::Type::Combinator.constant_of(1))
      old = empty.with_report_doubt(local, :redo)
      expect(described_class.left_by([empty], :y, old).report_doubts).not_to have_key(local)
      expect(described_class.left_by([empty.with_report_doubt(local)], :y, old).report_doubts[local].to_a).to eq([])
      expect(described_class.left_by([Rigor::Scope.empty], :y, old).report_doubts[local]).to contain_exactly(:redo)
    end

    it "keeps them where a loop's break or a retry carries the mark" do
      empty = Rigor::Scope.empty
      marked = empty.with_report_doubt(local, :redo)
      expect(described_class.joined(marked, :y, empty).report_doubts[local]).to contain_exactly(:redo)
      expect(described_class.carried([marked], empty).report_doubts[local]).to contain_exactly(:redo)
    end
  end

  # Issues #1375, #4149, #4131 — `$1` and the back references are nodes of their own, read among the globals.
  describe "a global's mark" do
    let(:string) { Rigor::Type::Combinator.nominal_of("String") }

    def read_of(name) = Prism.parse(name).value.statements.body.last
    def matched(*names) = names.reduce(Rigor::Scope.empty) { |scope, name| scope.with_global(name, string) }
    def declined?(name, scope) = described_class.declines?(read_of(name), scope, "call.undefined-method")

    it "is found at a read of each group, back reference, `$~` and `$?`" do
      names = %w[$1 $9 $12 $& $` $' $+ $~]
      scope = matched(*names.map(&:to_sym), :$?).doubt_match_globals.with_report_doubt(%i[global $?], :match)
      [*names, "$?"].each do |name|
        expect(declined?(name, scope)).to be(true), name
        expect(described_class.doubtful?(read_of("[#{name}.nil?]"), scope)).to be(true), name
      end
    end

    it "speaks of one name" do
      scope = matched(:$1, :$2).with_report_doubt(%i[global $1], :match)
      expect(declined?("$1", scope)).to be(true)
      expect(declined?("$2", scope)).to be(false)
    end

    it "goes with a match global's binding, so a match that follows binds the name afresh" do
      marked = matched(:$1, :$g).with_report_doubt(%i[global $g]).doubt_match_globals
      expect(marked.report_doubts).to eq(%i[global $1] => Set[:match], %i[global $g] => Set[])
      rebound = marked.forget_match_globals.with_global(:$1, string)
      expect(rebound.report_doubts).to eq(%i[global $g] => Set[])
      expect(declined?("$1", rebound)).to be(false)
    end

    # A mark that outlives its binding still withholds over the next one. Only a loop head's may go there, since the
    # rows another rule's mark withholds may be false.
    it "goes where no match global is bound only if a loop's head set it, and leaves every other" do
      global = %i[global $1]
      head = %i[reentered $1]
      marked = matched(:$1).doubt_match_globals.with_report_doubt(global, :retry).with_report_doubt(head, :match)
      unbound = marked.join(marked.forget_match_globals)
      expect(unbound.report_doubts).to eq(global => Set[:match, :retry], head => Set[:match])
      expect(unbound.forget_match_globals.report_doubts).to eq(global => Set[:match, :retry])
      expect(marked.forget_match_globals.report_doubts).to eq({})
      bare = matched(:$1).with_report_doubt(global)
      bare = bare.join(bare.forget_match_globals)
      expect(bare.forget_match_globals).to equal(bare)
    end

    it "unites the loop head's reasons with the global's own, and is read only while the global is bound" do
      scope = matched(:$1, :$~, :$?).with_report_doubt(%i[global $1], :retry)
      scope = %i[$1 $~ $?].reduce(scope) { |acc, name| acc.with_report_doubt([:reentered, name], :match) }
      expect(described_class.mark_of(read_of("$1"), scope)).to eq(Set[:match, :retry])
      ["$~", "$?", "$~[1]", "Regexp.last_match(1)"].each do |read|
        expect(described_class.mark_of(read_of(read), scope)).to eq(Set[:match]), read
      end
      unbound = scope.join(Rigor::Scope.empty)
      %w[$1 $~ $? $~[1]].each { |read| expect(described_class.mark_of(read_of(read), unbound)).to be_nil, read }
    end

    it "is read only while a match global is bound, as past a join with an arm that forgot it" do
      marked = matched(:$1).doubt_match_globals
      joined = marked.join(marked.forget_match_globals)
      expect(joined.global(:$1)).to be_nil
      expect(joined.report_doubts).to have_key(%i[global $1])
      expect(described_class.doubtful?(read_of("$1"), joined)).to be(false)
    end

    it "is set on no global but a match's" do
      expect(matched(:$g, :$?).doubt_match_globals.report_doubts).to eq({})
    end

    it "is carried to what is bound from it" do
      type = Rigor::Type::Combinator
      node = Prism.parse("y = $1 ? 1 : 2").value.statements.body.first
      scope = matched(:$1).with_local(:y, type.constant_of(0)).doubt_match_globals
      post = Rigor::Inference::StatementEvaluator.new(scope: scope).evaluate(node).last
      expect(post.report_doubts[%i[local y]]).to eq(Set[:match])
    end
  end

  describe ".declines?" do
    let(:node) { Prism.parse("y = 1; y").value.statements.body.last }
    let(:rules) { described_class::DECLINING_RULES.fetch(:redo).to_a }

    it "lists only rules there are" do
      listed = described_class::DECLINING_RULES.values.flat_map(&:to_a)
      expect(listed - Rigor::Analysis::CheckRules::ALL_RULES).to eq([])
    end

    it "answers for the rules a reason of the mark lists, and no other" do
      marked = Rigor::Scope.empty.with_report_doubt(%i[local y], :redo)
      rules.each { |rule| expect(described_class.declines?(node, marked, rule)).to be(true) }
      expect(described_class.declines?(node, marked, "def.return-type-mismatch")).to be(false)
      bare = Rigor::Scope.empty.with_report_doubt(%i[local y])
      rules.each { |rule| expect(described_class.declines?(node, bare, rule)).to be(false) }
    end

    it "lists no nil-receiver rule for a retry, whose `nil` the type already holds" do
      marked = Rigor::Scope.empty.with_report_doubt(%i[local y], :retry)
      expect(described_class.declines?(node, marked, "call.undefined-method")).to be(true)
      expect(described_class.declines?(node, marked, "call.argument-type-mismatch")).to be(true)
      expect(described_class.declines?(node, marked, "call.possible-nil-receiver")).to be(false)
    end

    it "lists and lifts a reason by the kind of variable it marks" do
      marked = Rigor::Scope.empty.with_report_doubt(%i[local y], :class_entry)
                           .with_report_doubt(%i[global $x], :class_entry, :typed)
      expect(described_class.names_with(:class_entry, :global, marked)).to eq(%i[$x])
      lifted = described_class.without_reason(%i[global $x], :class_entry, marked)
      expect(lifted.report_doubts).to eq(%i[local y] => Set[:class_entry], %i[global $x] => Set[:typed])
      bare = described_class.without_reason(%i[local y], :class_entry, lifted)
      expect(bare.report_doubts.keys).to eq([%i[global $x]])
    end

    it "asks the node itself, not what it is computed from" do
      marked = Rigor::Scope.empty.with_report_doubt(%i[local y], :redo)
      computed = Prism.parse("y = 1; [y]").value.statements.body.last
      expect(described_class.declines?(computed, marked, rules.first)).to be(false)
    end

    # Each call rule over a name the scope holds, with and without the reason.
    def rules_reported(source, type, reasons)
      scope = Rigor::Scope.empty(environment: Rigor::Environment.default).with_local(:x, type)
      scope = scope.with_report_doubt(%i[local x], *reasons) if reasons
      root = Prism.parse(source, scopes: [[:x]]).value
      index = Rigor::Inference::ScopeIndexer.index(root, default_scope: scope)
      Rigor::Analysis::CheckRules.diagnose(path: "t.rb", root: root, scope_index: index).map(&:rule)
    end

    string = Rigor::Type::Combinator.nominal_of("String")
    {
      "call.undefined-method" => ["x.no_such_method", string],
      "call.possible-nil-receiver" =>
        ["x.upcase", Rigor::Type::Combinator.union(string, Rigor::Type::Combinator.constant_of(nil))],
      "call.argument-type-mismatch" => ["[1].fetch(x)", string]
    }.each do |rule, (source, type)|
      it "stops `#{rule}` over a mark with a reason that lists it, and over no other mark" do
        expect(rules_reported(source, type, nil)).to include(rule)
        expect(rules_reported(source, type, [])).to include(rule)
        expect(rules_reported(source, type, [:redo])).not_to include(rule)
      end
    end
  end
end
