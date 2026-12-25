# frozen_string_literal: true

require "tmpdir"

require "rigor/analysis/parse_error_filter"
require "rigor/analysis/runner"
require "rigor/configuration"

# Issue #4113 — prism 2.x reports "dynamic constant assignment" for every `version:` on a constant `||=` / `&&=` /
# operator-write in a method body and on a constant `rescue => X` of a def's own rescue clause (ruby/prism#4143).
# CRuby 4.0 runs both, so a `target_ruby` older than 4.1 drops that error there. Prism 1.x reports nothing for these
# shapes, so the examples that parse them for real skip there.
RSpec.describe Rigor::Analysis::ParseErrorFilter do
  def skip_on_prism1
    skip "prism 1.x reports no dynamic constant assignment for these shapes" if Prism::VERSION.to_i < 2
  end

  def parse(source, version: "4.0")
    Prism.parse(source, version: version)
  end

  def messages(source, target_ruby, version: "4.0")
    described_class.errors(parse(source, version: version), target_ruby).map(&:message)
  end

  let(:accepted) do
    [
      "def registry = (REGISTRY ||= {})", "def b; X ||= 1; end", "def d; X += 1; end", "def f; X &&= 1; end",
      "def self.h; X ||= 1; end", "def a; foo { X ||= 1 }; end",
      "def a; foo; rescue => X; end", "def a; foo; rescue => X::Y; end", "def a; foo; rescue => self::Y; end",
      "def a; foo; rescue => ::X; end", "def a; foo; rescue E => X; rescue => Y; else; 1; ensure; 2; end",
      "def a; class << self; def b; foo; rescue => X; end; end; end"
    ]
  end

  # Each of these is a syntax error to CRuby 4.0 too (`RubyVM::InstructionSequence.compile` raises).
  let(:rejected) do
    [
      "def a; X = 1; end", "def a; A::X = 1; end", "def a; X, Y = 1, 2; end",
      "def a; begin; foo; rescue => X; end; end", "def a = begin; foo; rescue => X; end",
      "def a; foo do bar; rescue => X; end; end", "def a; def b; foo; rescue => X; end; end"
    ]
  end

  describe ".errors" do
    it "drops the error on each shape CRuby 4.0 runs when the target is 4.0" do
      skip_on_prism1

      accepted.each do |source|
        expect(parse(source).errors.map(&:message)).to all(eq("dynamic constant assignment")), source
        expect(messages(source, "4.0")).to eq([]), source
      end
    end

    it "keeps it on each shape CRuby 4.0 rejects" do
      rejected.each do |source|
        expect(messages(source, "4.0")).to include("dynamic constant assignment"), source
      end
    end

    it "drops it for every target older than 4.1 and keeps it from 4.1 and for `latest`" do
      skip_on_prism1

      ["def b; X ||= 1; end", "def a; foo; rescue => X; end"].each do |source|
        expect(%w[3.3 3.4.1 4.0.10].map { |target| messages(source, target) }).to all(be_empty)
        expect(%w[4.1 4.1.0 latest].map { |target| messages(source, target, version: "latest") })
          .to all(eq(["dynamic constant assignment"]))
      end
    end

    it "reads no target as the running Ruby, the syntax prism 2.x parses by default" do
      skip_on_prism1

      result = Prism.parse("def b; X ||= 1; end")
      stub_const("RUBY_VERSION", "4.0.10")
      expect(described_class.errors(result)).to eq([])
      stub_const("RUBY_VERSION", "4.1.0")
      expect(described_class.errors(result).map(&:message)).to eq(["dynamic constant assignment"])
    end

    it "reads the tree of a `Prism.parse_lex` result" do
      skip_on_prism1

      expect(described_class.clean?(Prism.parse_lex("def b; X ||= 1; end", version: "4.0"), "4.0")).to be(true)
    end

    it "keeps the plain `X = 1` error beside a dropped compound-write" do
      skip_on_prism1

      result = parse("def a\n  X ||= 1\n  Y = 2\nend\n")
      kept = described_class.errors(result, "4.0")

      expect(result.errors.size).to eq(2)
      expect(kept.map { |error| [error.message, error.location.start_line] })
        .to eq([["dynamic constant assignment", 3]])
    end

    # A stand-in error, so the span check runs on prism 1.x too: an error of the filtered type whose location spans
    # no accepted node is not dropped, and one that spans such a node is.
    it "drops an error only when an accepted node spans exactly its location" do
      source = "def b; X ||= 1; end"
      value = Prism.parse(source).value
      error_at = lambda do |start_offset, end_offset|
        location = Struct.new(:start_offset, :end_offset).new(start_offset, end_offset)
        Struct.new(:type, :location, :message).new(:write_target_in_method, location, "dynamic constant assignment")
      end
      on_node = error_at.call(7, 14)
      off_node = error_at.call(7, 13)
      other_type = Struct.new(:type, :location, :message).new(:unexpected_token_ignore, on_node.location, "other")
      result = Struct.new(:errors, :value).new([on_node, off_node, other_type], value)

      expect(described_class.errors(result, "4.0")).to eq([off_node, other_type])
      expect(described_class.errors(result, "4.1")).to eq([on_node, off_node, other_type])
    end
  end

  describe "in the analysis" do
    let(:source) do
      <<~RUBY
        def registry = (REGISTRY ||= {})
        def bump; COUNT += 1; end
        def risky; Integer("x"); rescue => LAST_ERROR; end
        def use; registry.zzz; end
      RUBY
    end

    def run_on(files, target_ruby:, workers: 0, pre_eval: [])
      Dir.mktmpdir do |dir|
        files.each { |name, body| File.write(File.join(dir, name), body) }
        configuration = Rigor::Configuration.new(
          "paths" => [File.join(dir, "code.rb")], "target_ruby" => target_ruby,
          "pre_eval" => pre_eval.map { |name| File.join(dir, name) }
        )
        store = workers.zero? ? nil : Rigor::Cache::Store.new(root: File.join(dir, ".rigor"))
        Dir.chdir(dir) do
          guarded_run(
            Rigor::Analysis::Runner.new(configuration: configuration, cache_store: store, workers: workers)
          ).diagnostics.map { |diagnostic| [File.basename(diagnostic.path), diagnostic.message] }
        end
      end
    end

    it "analyses the file when the target is 4.0, and reports the syntax error when it is 4.1" do
      skip_on_prism1

      expect(run_on({ "code.rb" => source }, target_ruby: "4.0"))
        .to eq([["code.rb", "undefined method `zzz' for {}"]])
      expect(run_on({ "code.rb" => source }, target_ruby: "4.1").map(&:last))
        .to eq(["dynamic constant assignment"] * 3)
    end

    it "does the same in a worker" do
      skip_on_prism1

      expect(run_on({ "code.rb" => source }, target_ruby: "4.0", workers: 1))
        .to eq([["code.rb", "undefined method `zzz' for {}"]])
      expect(run_on({ "code.rb" => source }, target_ruby: "4.1", workers: 1).map(&:last))
        .to eq(["dynamic constant assignment"] * 3)
    end

    # The `pre_eval:` scanner and its constant table read the patch file through the filter too: `String#shout` is
    # known, and `PATCH_LIMIT` reads as the 10 the file binds.
    it "reads a `pre_eval:` file with a memo in a patched method" do
      skip_on_prism1

      patch = <<~RUBY
        class String
          def shout = upcase
          def memo_table
            TABLE ||= {}
          end
        end
        PATCH_LIMIT = 10
      RUBY
      code = %("a".shout\nPATCH_LIMIT.zzz_const\n)

      expect(run_on({ "patch.rb" => patch, "code.rb" => code }, target_ruby: "4.0", pre_eval: ["patch.rb"]))
        .to eq([["code.rb", "undefined method `zzz_const' for Integer"]])
    end

    it "still reports a plain constant write in a method body" do
      expect(run_on({ "code.rb" => "def a\n  X = 1\nend\n" }, target_ruby: "4.0"))
        .to eq([["code.rb", "dynamic constant assignment"]])
    end
  end
end
