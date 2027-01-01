# frozen_string_literal: true

require "spec_helper"

# Issue #3109 — a mutation in place of a narrowed slot's value (`h[:k] << "s"`) leaves the slot's type naming the old
# elements, so a report on an element read out of it was false. The types stay; what is read out is marked.
RSpec.describe Rigor::Inference::SlotContentsDoubt, type: :runner do
  def diagnostics(source)
    analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source})).diagnostics
  end

  def dumps(source)
    diagnostics(source).filter_map { |d| d.message.delete_prefix("dump_type: ") if d.rule == "dump.type" }
  end

  def errors(source)
    diagnostics(source).select { |d| d.severity == :error }.map { |d| [d.rule, d.message] }
  end

  def body(*lines)
    "def touch(x) = x.replace([\"s\"])\ndef m(yes)\n  h = {}\n  h[:k] ||= [1]\n  #{lines.join("\n  ")}\nend\n"
  end

  def undefined(name, type) = [["call.undefined-method", "undefined method `#{name}' for #{type}"]]

  it "reports on the element while nothing mutated the value" do
    expect(errors(body("h[:k].last.upcase"))).to eq(undefined("upcase", 1))
  end

  # Where the value is mutated.
  {
    "a statement" => 'h[:k] << "s"',
    "a store into it" => 'h[:k][0] = "s"',
    "the value of a compound write" => '(h[:k] ||= []) << "s"',
    "one arm of a branch" => 'h[:k] << "s" if yes',
    "a block" => '2.times { h[:k] << "s" }',
    "a call it is handed to" => "touch(h[:k])",
    "an alias" => 't = h[:k]; t << "s"'
  }.each do |place, mutation|
    it "says nothing on the element after a mutation in #{place}" do
      expect(errors(body(mutation, "h[:k].last.upcase"))).to eq([])
    end
  end

  # How the element is read, and the rule that would report on it.
  {
    "a reader and an index" => "h[:k][-1].upcase",
    "a value built from it" => "[h[:k].last].first.upcase",
    "a local" => "v = h[:k].last\nv.upcase",
    "an instance variable" => "@v = h[:k].last\n@v.upcase",
    "a local that holds the value" => "v = h[:k]\nv.last.upcase",
    "a parenthesised read of such a local" => "v = h[:k]\n(v).last.upcase",
    "a local one arm writes" => "v = 1\nv = h[:k].last if yes\nv.upcase",
    "a value built from such a local" => "v = h[:k].last\n[v].first.upcase",
    "a local that held the value before" => "v = h[:k]\nv = h[:k].last\nv.upcase",
    "a compound write of such a local" => "v = h[:k]\nv &&= h[:k].last\nv.upcase",
    "a multiple assignment" => "a, b = h[:k]\nb.upcase",
    "a pattern" => "case h[:k]\nin [_, x] then x.upcase\nend"
  }.each do |form, use|
    it "says nothing on an element read through #{form}" do
      source = ->(statement) { body(statement, use) }
      expect(errors(source.call("nil"))).not_to be_empty
      expect(errors(source.call('h[:k] << "s"'))).to eq([])
    end
  end

  # The rules that report on what a value is: the value first stored, the one the mutation puts in, and the use.
  {
    "call.argument-type-mismatch" => ['"s"', "1", "3 & h[:k].last"],
    "call.wrong-arity" => ["1", '"s"', "h[:k].last.succ(1)"],
    "call.raise-non-exception" => ["1", '"s"', "raise h[:k].last"],
    "flow.always-raises" => ["0", "1", "3 / h[:k].last"]
  }.each do |rule, (first, second, use)|
    it "holds back #{rule} on an element" do
      source = ->(statement) { "def m\n  h = {}\n  h[:k] ||= [#{first}]\n  #{statement}\n  #{use}\nend\n" }
      expect(errors(source.call("nil")).map(&:first)).to eq([rule])
      expect(errors(source.call("h[:k] << #{second}"))).to eq([])
    end
  end

  # What still reports.
  {
    "a call on the value itself" => ["h[:k].lst", "lst", "Array[1]"],
    "a call on the value in parentheses" => ["(h[:k]).lst", "lst", "Array[1]"],
    "a call on a local that holds the value" => ["v = h[:k]\nv.lst", "lst", "Array[1]"],
    "a local written afresh" => ["v = h[:k].last\nv = 3\nv.upcase", "upcase", 3],
    "a slot of another receiver" => ["g = {}\ng[:k] ||= [3]\ng[:k].last.upcase", "upcase", 3],
    "a slot of a receiver bound again" => ["h = {}\nh[:k] ||= [3]\nh[:k].last.upcase", "upcase", 3],
    "a block parameter of the name of a marked local" =>
      ["v = h[:k].last\n[3].each { |v| v.upcase }", "upcase", 3]
  }.each do |form, (use, name, type)|
    it "reports on #{form}" do
      expect(errors(body('h[:k] << "s"', use))).to eq(undefined(name, type))
    end
  end

  describe "def.return-type-mismatch" do
    def returned(statement, result, declared: "String", first: "[1]")
      source = "class T\n  def m(s)\n    h = {}\n    h[:k] ||= #{first}\n    #{statement}\n    #{result}\n  end\nend\n"
      sig = { "t.rbs" => "class T\n  def m: (String) -> #{declared}\nend\n" }
      analyze(source, sig: sig).diagnostics.map(&:qualified_rule).grep(/return-type/)
    end

    {
      "itself" => "h[:k].last",
      "in parentheses" => "(h[:k].last)",
      "through a local" => "v = h[:k].last\nv",
      "through an instance variable" => "@v = h[:k].last\n@v",
      "through a local that holds the value" => "v = h[:k]\nv.last"
    }.each do |form, result|
      it "is held back on an element returned #{form}" do
        expect(returned("puts 1", result)).to eq(["def.return-type-mismatch"])
        expect(returned('h[:k] << "s"', result)).to eq([])
      end
    end

    it "stays on the slot itself, and on a value that has nothing to do with it" do
      expect(returned('h[:k] << "s"', "h[:k]")).to eq(["def.return-type-mismatch"])
      expect(returned('h[:k] << "s"', "5")).to eq(["def.return-type-mismatch"])
      expect(returned('v = h[:k].last; h[:k] << "s"; v = 5', "v")).to eq(["def.return-type-mismatch"])
    end

    # The message of the one report on `def m(yes)`, whose slot `h[:k]` holds a mutated `[1]` before `statement`.
    def message(statement, before: 'h[:k] << "s"')
      source = "class T\n  def m(yes)\n    h = {}\n    h[:k] ||= [1]\n    #{before}\n    #{statement}\n  end\nend\n"
      found = analyze(source, sig: { "t.rbs" => "class T\n  def m: (untyped) -> String\nend\n" }).diagnostics
      found.select { |diagnostic| diagnostic.qualified_rule == "def.return-type-mismatch" }.map(&:message)
    end

    def mismatch(inferred) = ["return-type mismatch on `m': declared String, inferred #{inferred}"]

    # A statement that only mentions the slot returns something else.
    {
      "in an arm of an `if`" => ["if yes; puts h[:k].last; 5; else 6 end", "5 | 6"],
      "in an arm of an `if` that gives `nil`" => ["if yes; puts h[:k].last; nil else nil end", "nil"],
      "in a loop" => ["i = 0; until i > 1; i += 1; puts h[:k].last; end", "nil"],
      "in a predicate" => ["if h[:k].empty? then 5 else 6 end", "5 | 6"],
      "in an arm of a `case`" => ["case yes when 1 then puts(h[:k].size); 5 else 6 end", "5 | 6"],
      "in a `begin` with a `rescue`" => ["begin; puts h[:k].last; 5; rescue; 6; end", "5 | 6"],
      "in a block" => ["[1, 2].each { |q| puts h[:k].last }", "Array[Integer]"],
      "in a local an arm writes again" => ["v = h[:k].last; if yes then v = 5; v else 6 end", "5 | 6"]
    }.each do |place, (statement, inferred)|
      it "stays where the element is read #{place}" do
        expect(message(statement)).to eq(mismatch(inferred))
      end
    end

    # Known limit: which arm mismatches is not recorded, so these reports, false where the element is a String, stay.
    {
      "an `if`" => 'if yes; h[:k] << "s"; h[:k].last; else "q" end',
      "a `case`" => 'case yes when 1 then h[:k] << "s"; h[:k].last; else "q" end',
      "a `begin`" => 'begin; h[:k] << "s"; h[:k].last; end',
      "a `begin` with a `rescue`" => 'begin; h[:k] << "s"; h[:k].last; rescue; "q"; end',
      "an `if`, through a local" => 'if yes; h[:k] << "s"; v = h[:k].last; v; else "q" end'
    }.each do |kind, statement|
      it "stays on an element that is an arm's value in #{kind}" do
        expect(message(statement, before: "puts 1").size).to eq(1)
      end
    end

    it "is held back on a call given a block where its receiver or an argument reads the element" do
      expect(message("h[:k].last.then { |q| 5 }")).to eq([])
      expect(message("Integer(h[:k].last) { |q| 5 }")).to eq([])
    end

    it "stays on a value with another mark alone" do
      source = "class T\n  def m\n    $q = nil\n    while foo\n      $q = 2\n    end\n    w = $q\n    w\n  end\nend\n"
      found = analyze(source, sig: { "t.rbs" => "class T\n  def m: () -> Array[String]\n  def foo: () -> bool\nend\n" })
      expect(found.diagnostics.map(&:qualified_rule)).to include("def.return-type-mismatch")
    end

    # The other marks say that the value may not be `nil`, and nothing of its class (#4131).
    it "declines for no other reason than an element's, but over a `nil`" do
      Rigor::Inference::ReportDoubt::DECLINING_RULES.each_key do |reason|
        scope = Rigor::Scope.empty.with_local(:v, Rigor::Type::Combinator.constant_of(1))
                            .with_report_doubt(%i[local v], reason)
        read = Prism.parse("v = 1; v").value.statements.body.last
        expect(described_class.declines?(read, scope, "def.return-type-mismatch")).to be(reason == :element)
      end
    end
  end

  # A type that names no contents has no stale part.
  {
    "an untyped array" => ["[]", '<< "s"', "size.nope", "non-negative-int"],
    "a string" => ['+"a"', '<< "s"', "strip.nope", "String"]
  }.each do |kind, (value, mutation, use, type)|
    it "reports on a value computed from #{kind}" do
      source = "def m\n  h = {}\n  h[:k] ||= #{value}\n  h[:k] #{mutation}\n  h[:k].#{use}\nend\n"
      expect(errors(source)).to eq(undefined("nope", type))
    end
  end

  # A slot any rule marked: whether its type names what an object holds, which is what a mutation in place changes.
  describe "the type of a marked slot" do
    type = Rigor::Type::Combinator
    {
      true => {
        "a tuple" => type.tuple_of(type.constant_of(1)),
        "a string literal" => type.constant_of("a"),
        "an array of a class" => type.nominal_of("Array", type_args: [type.nominal_of("Integer")]),
        "a hash with one untyped argument" =>
          type.nominal_of("Hash", type_args: [type.untyped, type.nominal_of("Integer")]),
        "a union with a tuple" => type.union(type.constant_of(1), type.tuple_of(type.constant_of(1)))
      },
      false => {
        "a number" => type.constant_of(1),
        "a range of numbers" => type.integer_range(1, 5),
        "a union of numbers" => type.union(type.constant_of(1), type.constant_of(2)),
        "a union with an untyped value" => type.union(type.constant_of(1), type.untyped),
        "a class without arguments" => type.nominal_of("String"),
        "an array of untyped values" => type.nominal_of("Array", type_args: [type.untyped])
      }
    }.each do |contents, types|
      types.each do |name, held|
        it "#{contents ? 'holds back' : 'keeps'} a report on what is read out of #{name}" do
          slot = %i[local h k]
          scope = Rigor::Scope.empty.with_indexed_narrowing(*slot, held).with_report_doubt(slot)
          read = Prism.parse("h = 1; h[:k].first").value.statements.body.last
          expect(described_class.declines?(read, scope, "call.undefined-method")).to be(contents)
        end
      end
    end
  end

  it "reports on a definition whose body reads a slot of the same name" do
    source = body('h[:k] << "s"', "(def q(h) = h[:k].last).nope")
    expect(errors(source)).to eq(undefined("nope", ":q"))
  end

  # `StatementEvaluator#thread_operand` types an operand apart from an earlier one that left another scope.
  it "makes no other scope of one that has the mark, for a write in an operand" do
    slot = %i[local h k]
    scope = Rigor::Scope.empty.with_indexed_narrowing(*slot, Rigor::Type::Combinator.tuple_of)
                        .with_report_doubt(slot).with_report_doubt(%i[local v])
    write = Prism.parse("h = 1; v = h[:k].last").value.statements.body.last
    expect(Rigor::Inference::ReportDoubt.spread(write, scope)).to equal(scope)
    fresh = Rigor::Inference::ReportDoubt.spread(write, scope.without_report_doubt(%i[local v]))
    expect(fresh.report_doubts[%i[local v]]).to include(:element)

    several = Prism.parse("h = 1; v, = h[:k]").value.statements.body.last
    expect(Rigor::Inference::ReportDoubt.spread(several, scope)).to equal(scope)
  end

  # What a mark holds without this rule's reasons decides whether a scope is another one, as if the rule were not there.
  describe "beside a `:typed` mark, and on a write in an operand" do
    let(:slot) { %i[local h k] }
    let(:held) { Rigor::Scope.empty.with_indexed_narrowing(*slot, Rigor::Type::Combinator.tuple_of) }

    def last(source) = Prism.parse("h = v = w = 1; #{source}").value.statements.body.last

    # `scope` past the write `source`, which makes another scope.
    def past(source, scope)
      Rigor::Inference::ReportDoubt.bind(last(source), scope.with_local(:z, Rigor::Type::Combinator.untyped), scope)
    end

    it "hands on nothing of a mark that is `:typed` alone" do
      scope = past("v = h[:k].last", held.with_report_doubt(slot, :typed))
      expect(scope.report_doubts[%i[local v]]).to eq(Set[:typed, :element])
      expect(Rigor::Inference::ReportDoubt.spread(last("w = v"), scope)).to equal(scope)
    end

    it "hands on the mark that was there without `:typed`" do
      scope = past("v = h[:k].last", held.with_report_doubt(slot).with_report_doubt(slot, :typed))
      spread = Rigor::Inference::ReportDoubt.spread(last("w = v"), scope)
      expect(spread.report_doubts[%i[local w]]).to eq(Set[:plain, :element])
    end

    it "keeps a mark without a reason apart from a `:typed` one it meets" do
      ref = %i[local v]
      scope = past("v = h[:k].last", held.with_report_doubt(slot))
      expect(scope.with_report_doubt(ref, :typed).report_doubts[ref]).to eq(Set[:element, :typed, :plain])
      typed = held.with_report_doubt(ref, :typed, :element)
      expect(typed.with_report_doubt(ref).report_doubts[ref]).to eq(Set[:typed, :element, :plain])
      expect(typed.with_report_doubt(ref, :plain).report_doubts[ref]).to eq(Set[:typed, :element, :plain])
      alone = held.with_report_doubt(ref, :typed)
      expect(alone.with_report_doubt(ref, :element).report_doubts[ref]).to eq(Set[:typed, :element, :plain])
    end

    it "makes no other scope for a mark that is there" do
      scope = past("w = h[:k]", past("v = h[:k].last", held.with_report_doubt(slot)))
      ["w = v", "w, = v"].each do |write|
        expect(Rigor::Inference::ReportDoubt.spread(last(write), scope)).to equal(scope)
      end
      expect(scope.with_report_doubt(%i[local w], :element)).to equal(scope)
      expect(scope.with_report_doubt(%i[local v], :contents)).to equal(scope)
    end
  end

  it "says nothing where one statement first gives the slot its type and mutates the value" do
    source = "def m\n  h = {}\n  (h[:k] ||= [1]) << 's'\n  h[:k].last.upcase\nend\n"
    expect(errors(source)).to eq([])
  end

  it "says nothing on an element another slot holds" do
    use = "g = {}\ng[:j] ||= h[:k].last\ng[:j].upcase"
    expect(errors(body('h[:k] << "s"', use))).to eq([])
  end

  it "keeps the types" do
    source = body('h[:k] << "s"', "dump_type(h[:k])", "dump_type(h[:k].last)")
    expect(dumps(source)).to eq(["Array[1]", "1"])
  end
end
