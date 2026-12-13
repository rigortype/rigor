# frozen_string_literal: true

require "spec_helper"

# ADR-116 WD1 / C4 — {CheckRules::ReturnInEnsureCollector.diagnostics}, the collector's message builder, on the
# results of a parsed snippet: no runner. `collector_diagnostic_builders_spec.rb` pins the same builder through the
# whole run.
#
# Mutation-proved: each guard line of the builder was blanked in turn and an example here failed. It has none.
RSpec.describe Rigor::Analysis::CheckRules::ReturnInEnsureCollector do
  def rows(source)
    program = Prism.parse(source).value
    scope_index = Rigor::Inference::ScopeIndexer.index(program, default_scope: Rigor::Scope.empty)
    results = described_class.new(scope_index).collect(program)
    described_class.diagnostics("mem.rb", results)
  end

  it "builds a warning at the `return` keyword" do
    row = rows("def t\n  1\nensure\n  puts 1; return 2\nend\n").first

    expect([row.rule, row.severity, row.path, row.line, row.column, row.message]).to eq(
      [Rigor::Analysis::CheckRules::RULE_RETURN_IN_ENSURE, :warning, "mem.rb", 4, 11,
       "`return' inside `ensure' discards the method's in-flight return value and swallows any in-flight exception"]
    )
  end

  it "builds one row per `return`, in source order" do
    expect(rows("def t\n  1\nensure\n  return 1\n  return 2\nend\n").map(&:line)).to eq([4, 5])
  end

  it "builds nothing from no results" do
    expect(described_class.diagnostics("mem.rb", [])).to eq([])
  end

  # #3261 / #3479 — a `return` inside the block of a method-defining call opens the defined method's frame:
  # direct `define_method` / `define_singleton_method` with any receiver, and the reflective spellings that
  # name one literally. Each shape is one `ensure` clause holding the single statement under test.
  describe "method-defining calls in an ensure clause" do
    def ensure_rows(statement)
      rows("def t\n  1\nensure\n  #{statement}\nend\n")
    end

    {
      "send(:define_method, :w) { return 1 }" => [],
      "__send__(:define_method, :w) { return 1 }" => [],
      "public_send(:define_method, :w) { return 1 }" => [],
      "send(\"define_method\", :w) { return 1 }" => [],
      "self.class.send(:define_method, :w) { return 1 }" => [],
      "define_method(:w) { return 1 }" => [],
      "self.class.define_method(:w) { return 1 }" => [],
      "define_singleton_method(:w) { return 1 }" => [],
      "self.define_singleton_method(:w) { return 1 }" => [],
      "send(:define_singleton_method, :w) { return 1 }" => [],
      "send(\"define_singleton_method\", :w) { return 1 }" => [],
      "__send__(:define_singleton_method, :w) { return 1 }" => [],
      "public_send(:define_singleton_method, :w) { return 1 }" => [],
      "self.public_send(:define_singleton_method, :w) { return 1 }" => []
    }.each do |statement, expected|
      it "does not report `#{statement}`" do
        expect(ensure_rows(statement).map(&:line)).to eq(expected)
      end
    end

    it "reports `send(:instance_exec) { return 1 }`, whose return leaves the enclosing method" do
      expect(ensure_rows("send(:instance_exec) { return 1 }").map(&:line)).to eq([4])
    end

    it "reports `send(:tap) { return 1 }`" do
      expect(ensure_rows("send(:tap) { return 1 }").map(&:line)).to eq([4])
    end

    it "reports a direct `instance_exec { return 1 }`, whose return leaves the enclosing method" do
      expect(ensure_rows("instance_exec { return 1 }").map(&:line)).to eq([4])
    end

    it "reports a direct `tap { return 1 }`" do
      expect(ensure_rows("tap { return 1 }").map(&:line)).to eq([4])
    end

    # A computed name is not read, so the call keeps today's answer: its block is a plain block and reports.
    it "keeps reporting `send(meth, :w) { return 1 }` with a non-literal name" do
      expect(ensure_rows("send(meth, :w) { return 1 }").map(&:line)).to eq([4])
    end
  end

  # #3953 — `Kernel#lambda` is private, so `self.lambda { … }` runs through it (any other
  # explicit receiver raises NoMethodError); `self.send` / `self.__send__` naming `lambda`
  # reach it too. `public_send` cannot reach a private method and stays a plain block.
  # Round 1 — `send` reaches the private method on ANY receiver, and `Kernel.lambda` (a public
  # module function) runs directly; both stay silent. A direct call on any other receiver, and
  # `public_send` anywhere, still fire.
  describe "self lambda calls in an ensure clause" do
    def ensure_rows(statement)
      rows("def t\n  1\nensure\n  #{statement}\nend\n")
    end

    {
      "self.lambda { return 1 }" => [],
      "self.send(:lambda) { return 1 }" => [],
      "self.__send__(:lambda) { return 1 }" => [],
      "self.send(\"lambda\") { return 1 }" => [],
      "self.public_send(:lambda) { return 1 }" => [4],
      "send(:lambda) { return 1 }" => [],
      "__send__(:lambda) { return 1 }" => [],
      "send(\"lambda\") { return 1 }" => [],
      "other.send(:lambda) { return 1 }" => [],
      "other.__send__(\"lambda\") { return 1 }" => [],
      "Kernel.lambda { return 1 }" => [],
      "::Kernel.lambda { return 1 }" => [],
      "Object::Kernel.lambda { return 1 }" => [],
      "::Object::Kernel.lambda { return 1 }" => [],
      "Kernel::lambda { return 1 }" => [],
      "other.public_send(:lambda) { return 1 }" => [4],
      "other.lambda { return 1 }" => [4],
      "self.send(meth) { return 1 }" => [4]
    }.each do |statement, expected|
      it "reports `#{statement}` as #{expected.inspect}" do
        expect(ensure_rows(statement).map(&:line)).to eq(expected)
      end
    end

    it "still reports a bare return beside the self lambda" do
      expect(rows("def t\n  1\nensure\n  self.lambda { return 1 }\n  return 2\nend\n").map(&:line)).to eq([5])
    end
  end

  it "keeps the per-result builder private" do
    expect(described_class.respond_to?(:build_return_in_ensure_diagnostic)).to be(false)
  end
end
