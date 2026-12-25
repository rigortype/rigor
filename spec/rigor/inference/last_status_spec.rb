# frozen_string_literal: true

require "spec_helper"
require "prism"

# Issue #1360 — `$?` is the thread's last child status: a subprocess that waits for its child sets it to a
# `Process::Status`, and a `wait` with `WNOHANG` or a `waitall` may set it back to nil.
RSpec.describe Rigor::Inference::LastStatus do
  let(:scope) { Rigor::Scope.empty(environment: Rigor::Environment.default) }
  let(:status_t) { Rigor::Type::Combinator.nominal_of("Process::Status") }

  def last_statement(source) = Prism.parse(source).value.statements.body.last

  # The indexed scope and node of the last statement of `source`.
  def indexed_last(source)
    tree = Prism.parse(source).value
    index = Rigor::Inference::ScopeIndexer.index(tree, default_scope: scope)
    node = tree.statements.body.last
    [node, index[node]]
  end

  describe ".sets?" do
    it "names a command, `system` on `Kernel`'s spellings, and a `Process` wait without flags" do
      ["`true`", "%x(true)", "`echo \#{x}`", "system('x')", "self.system('x')", "Kernel.system('x')",
       "::Kernel.system('x', out: nil)", "Process.wait", "Process.wait(pid)", "::Process.waitpid(pid)",
       "Process.wait2(pid)", "Process.waitpid2(pid)"].each do |source|
        expect(described_class.sets?(last_statement(source), scope)).to be(true), source
      end
    end

    it "does not name a wait with flags, a wait on another receiver, `spawn`, `last_status` or `IO.popen`" do
      ["Process.wait(pid, Process::WNOHANG)", "Process.wait(*args)", "Process.wait(...)", "cv.wait(mutex)",
       "Process.waitall", "spawn('x')", "Process.last_status", "IO.popen('x')", "io.system('x')",
       "Process.detach(pid)"].each do |source|
        expect(described_class.sets?(last_statement(source), scope)).to be(false), source
      end
    end

    # A program's own `system`, backtick or `wait` runs Ruby code in its place.
    it "does not name a subprocess call whose name the program defines" do
      ["def system(*) = true\nsystem('x')", "def `(cmd) = cmd\n`x`",
       "module Process; def self.wait(*) = nil; end\nProcess.wait(1)"].each do |source|
        node, node_scope = indexed_last(source)
        expect(described_class.sets?(node, node_scope)).to be(false), source
      end
      node, node_scope = indexed_last("def other = 1\nsystem('x')")
      expect(described_class.sets?(node, node_scope)).to be(true)
    end

    it "requires the `Process` constant to resolve to the core module" do
      tree = Prism.parse("module App; module Process; end; end\nmodule App; Process.wait(1); end").value
      index = Rigor::Inference::ScopeIndexer.index(tree, default_scope: scope)
      call = tree.statements.body.last.body.body.last
      expect(index[call].type_of(call.receiver).describe(:short)).to eq("singleton(App::Process)")
      expect(described_class.sets?(call, index[call])).to be(false)
      core = Prism.parse("module App; end\nmodule App; Process.wait(1); end").value
      core_index = Rigor::Inference::ScopeIndexer.index(core, default_scope: scope)
      core_call = core.statements.body.last.body.body.last
      expect(described_class.sets?(core_call, core_index[core_call])).to be(true)
    end
  end

  describe ".certainly_sets?" do
    it "reads a command in the receiver chain or an argument, and in parentheses" do
      ["`a`.strip", "`a`.lines.map(&:chomp)", "puts(`a`)", "log(x, system('y'))", "(`a`).size"].each do |source|
        expect(described_class.certainly_sets?(last_statement(source), scope)).to be(true), source
      end
    end

    it "does not read a command that may not run: in a block, a branch, a safe-navigation argument or a literal" do
      ["items.each { `a` }", "x&.y(`a`)", "ok && `a`", "ok ? `a` : nil", "[`a`]", "log(ok ? `a` : 1)"]
        .each do |source|
          expect(described_class.certainly_sets?(last_statement(source), scope)).to be(false), source
        end
    end
  end

  describe ".clears?" do
    it "names a wait that may pass `WNOHANG`, on any receiver, `waitall`, and a `send` naming either" do
      ["Process.wait(pid, Process::WNOHANG)", "Process.waitpid2(-1, flags)", "Process.wait(*args)",
       "Process.wait(...)", "cv.wait(mutex, 1)", "Process.waitall", "Process.send(:wait, pid, 1)",
       "Process.__send__('waitall')"].each do |source|
        expect(described_class.clears?(last_statement(source))).to be(true), source
      end
    end

    it "does not name a blocking wait, another call or a computed `send`" do
      ["Process.wait(pid)", "Process.wait", "cv.wait(mutex)", "system('x')", "obj.send(name, 1)",
       "obj.send(\"\\xff\")", "`x`"].each do |source|
        expect(described_class.clears?(last_statement(source))).to be(false), source
      end
    end

    it "is gathered for the file by the scope indexer" do
      _, clearing = indexed_last("def reap = Process.wait(-1, Process::WNOHANG)\nsystem('x')")
      _, plain = indexed_last("def run = Process.wait(1)\nsystem('x')")

      expect(clearing.discovery.clears_last_status).to be(true)
      expect(plain.discovery.clears_last_status).to be(false)
    end
  end

  describe ".after" do
    it "binds `$?` past a statement that certainly ran a subprocess, and nowhere in a file that may clear it" do
      node = last_statement("system('x')")

      expect(described_class.after(node, scope, scope).global(:$?)).to eq(status_t)
      expect(described_class.after(last_statement("log('x')"), scope, scope)).to equal(scope)
      clearing = scope.with_discovery(scope.discovery.with(clears_last_status: true))
      expect(described_class.after(node, clearing, clearing)).to equal(clearing)
    end
  end

  describe ".rescues?" do
    def rescues?(source) = described_class.rescues?(last_statement(source))

    it "names a rescue clause or a rescue modifier anywhere `node` runs it, a block it passes included" do
      ["begin; a; rescue; b; end", "a rescue nil", "x = (a rescue raise)", "log((a rescue nil))",
       "items.each { |i| i.run rescue nil }", "items.each do |i| i.run; rescue Timeout::Error; nil; end",
       "if ok then (a rescue nil) end"].each do |source|
        expect(rescues?(source)).to be(true), source
      end
    end

    it "does not name one in a `def`, a lambda or a block a call keeps to run later, nor a body without one" do
      ["def run = (a rescue nil)", "f = -> { a rescue nil }", "g = proc { a rescue nil }",
       "Thread.new { a rescue nil }", "items.each { |i| i.run }", "begin; a; ensure; b; end"].each do |source|
        expect(rescues?(source)).to be(false), source
      end
      expect(described_class.rescues?(nil)).to be(false)
    end
  end

  # Issue #1439 — a block body runs again after it ran, and an earlier run may have left a rescue whose exception came
  # while a subprocess waited.
  describe ".block_entry" do
    let(:bound) { scope.with_global(:$?, status_t) }

    def block_of(source) = last_statement(source).block

    it "leaves `$?` unbound for a body that holds a rescue" do
      expect(described_class.block_entry(bound, block_of("3.times { system('x') rescue nil }")).global(:$?)).to be_nil
      expect(described_class.block_entry(bound, block_of("3.times do; run; rescue Interrupt; end")).global(:$?))
        .to be_nil
    end

    it "keeps the scope for a body without one, an empty body, and a scope that does not bind `$?`" do
      expect(described_class.block_entry(bound, block_of("3.times { $?.success? }"))).to equal(bound)
      expect(described_class.block_entry(bound, block_of("3.times { f = -> { run rescue nil } }"))).to equal(bound)
      expect(described_class.block_entry(bound, block_of("3.times { }"))).to equal(bound)
      expect(described_class.block_entry(scope, block_of("3.times { run rescue nil }"))).to equal(scope)
    end

    # A cost bound: every block entry comes through here, and the body is walked only where there is a `$?` to drop.
    it "does not read the body of a block entered without `$?`" do
      allow(described_class).to receive(:rescues?).and_call_original
      described_class.block_entry(scope, block_of("3.times { run rescue nil }"))

      expect(described_class).not_to have_received(:rescues?)
    end
  end

  # The issue's gate. Ruby: with `Timeout.timeout(0.2) { system("sleep 2") }` under `rescue Timeout::Error` in the
  # body, `$?.class` is `Process::Status` on the first pass and `NilClass` on the second, in the block and in the loop.
  describe "a body that runs again after a rescue", type: :runner do
    def dumped_types(source)
      analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source})).diagnostics.filter_map do |diagnostic|
        diagnostic.message.delete_prefix("dump_type: ") if diagnostic.message.start_with?("dump_type")
      end
    end

    def rescuing_bodies = <<~RUBY
      def with_times
        system("a")
        3.times do
          dump_type($?)
          begin
            system("b")
          rescue Interrupt
          end
          dump_type($?)
        end
      end

      def with_while(n)
        system("a")
        while n > 0
          dump_type($?)
          begin
            system("b")
          rescue Interrupt
          end
          n -= 1
        end
        dump_type($?)
      end

      def with_modifier
        system("a")
        3.times { dump_type($?); (system("b") rescue nil) }
      end
    RUBY

    it "reads `$?` unbound at the start of a block or loop body that holds a rescue" do
      expect(dumped_types(rescuing_bodies)).to eq(["Dynamic[top]"] * 5)
    end

    # Ruby: `[true, true, true]` for the first, and `[true, true]` for each of the others: the rescue in a lambda or
    # a kept block runs where that is called.
    it "keeps `Process::Status` in a body that holds none, or holds one only in a lambda or a kept block" do
      expect(dumped_types(<<~RUBY)).to eq(["Process::Status"] * 4)
        def no_rescue
          system("a")
          3.times { dump_type($?); $?.success? }
        end

        def subprocess_only
          system("a")
          3.times { dump_type($?); system("b") }
        end

        def rescue_in_lambda
          system("a")
          2.times { f = -> { system("b") rescue nil }; dump_type($?); f }
        end

        def rescue_in_kept_block
          system("a")
          2.times { g = proc { system("b") rescue nil }; dump_type($?); g }
        end
      RUBY
    end

    # The block-return pass of the typer enters through the same chain as the statement walk. Ruby:
    # `[Process::Status, Process::Status]` for `value_position`, whose command is never interrupted.
    it "reads the same entry where the block's value is typed" do
      expect(dumped_types(<<~RUBY)).to eq(["[Dynamic[top], Dynamic[top]]", "[Process::Status, Process::Status]"])
        def value_position
          system("a")
          [1, 2].map { v = $?; (system("b") rescue nil); v }
        end
        dump_type(value_position)

        def value_position_plain
          system("a")
          [1, 2].map { v = $?; system("b"); v }
        end
        dump_type(value_position_plain)
      RUBY
    end

    it "still reports a method `Process::Status` lacks where `$?` is bound" do
      result = analyze(<<~RUBY)
        def after_system # Ruby: raises NoMethodError
          system("a")
          $?.no_such_method
        end
      RUBY

      expect(result.diagnostics.map { |d| d.rule.to_s }).to eq(["call.undefined-method"])
    end
  end

  describe ".restore_unless_set" do
    it "keeps what an `ensure` clause bound, and otherwise takes what it entered with" do
      bound = scope.with_global(:$?, status_t)

      expect(described_class.restore_unless_set(scope, bound).global(:$?)).to eq(status_t)
      expect(described_class.restore_unless_set(bound, scope)).to equal(bound)
      expect(described_class.restore_unless_set(scope, scope)).to equal(scope)
      expect(described_class.restore_unless_set(bound, bound).global(:$?)).to eq(status_t)
    end
  end
end
