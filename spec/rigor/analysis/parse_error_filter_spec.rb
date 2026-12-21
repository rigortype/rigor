# frozen_string_literal: true

require "tmpdir"

require "rigor/analysis/parse_error_filter"
require "rigor/analysis/runner"
require "rigor/configuration"

# Issue #4113 — prism 2.x reports a constant `||=` / `&&=` / operator-write in a method body as "dynamic constant
# assignment" for every `version:` (ruby/prism#4143). CRuby 4.0 runs it, so a `target_ruby` of 4.0 or older drops that
# one error. Prism 1.x reports nothing for these writes, so the examples that parse them for real skip there.
RSpec.describe Rigor::Analysis::ParseErrorFilter do
  def skip_on_prism1
    skip "prism 1.x reports no dynamic constant assignment for a constant compound-write" if Prism::VERSION.to_i < 2
  end

  def parse(source, version: "4.0")
    Prism.parse(source, version: version)
  end

  def messages(source, target_ruby, version: "4.0")
    described_class.errors(parse(source, version: version), target_ruby).map(&:message)
  end

  describe ".errors" do
    it "drops the error for each constant compound-write form in a method body when the target is 4.0" do
      skip_on_prism1

      [
        "def registry = (REGISTRY ||= {})", "def b; X ||= 1; end", "def d; X += 1; end", "def f; X &&= 1; end",
        "def self.h; X ||= 1; end", "def a; foo { X ||= 1 }; end"
      ].each do |source|
        expect(parse(source).errors.map(&:message)).to eq(["dynamic constant assignment"]), source
        expect(messages(source, "4.0")).to eq([]), source
      end
    end

    it "drops it for every target older than 4.1 and keeps it from 4.1 and for `latest`" do
      skip_on_prism1

      source = "def b; X ||= 1; end"
      expect(%w[3.3 3.4.1 4.0.10].map { |target| messages(source, target) }).to all(be_empty)
      expect(%w[4.1 4.1.0 latest].map { |target| messages(source, target, version: "latest") })
        .to all(eq(["dynamic constant assignment"]))
    end

    it "keeps the plain `X = 1` error beside a dropped compound-write" do
      skip_on_prism1

      result = parse("def a\n  X ||= 1\n  Y = 2\nend\n")
      kept = described_class.errors(result, "4.0")

      expect(result.errors.size).to eq(2)
      expect(kept.map { |error| [error.message, error.location.start_line] })
        .to eq([["dynamic constant assignment", 3]])
    end

    it "keeps the plain `X = 1` error on every prism line" do
      expect(messages("def a; X = 1; end", "4.0")).to eq(["dynamic constant assignment"])
    end

    # A stand-in error, so the span check runs on prism 1.x too: an error of the filtered type whose location spans
    # no compound-write node is not dropped, and one that spans such a node is.
    it "drops an error only when a compound-write node spans exactly its location" do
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
      RUBY
    end

    def run_on(source, target_ruby:, workers: 0)
      Dir.mktmpdir do |dir|
        path = File.join(dir, "code.rb")
        File.write(path, source)
        configuration = Rigor::Configuration.new("paths" => [path], "target_ruby" => target_ruby)
        store = workers.zero? ? nil : Rigor::Cache::Store.new(root: File.join(dir, ".rigor"))
        Dir.chdir(dir) do
          guarded_run(
            Rigor::Analysis::Runner.new(configuration: configuration, cache_store: store, workers: workers)
          ).diagnostics.map(&:message)
        end
      end
    end

    it "analyses a method body's constant compound-writes without a syntax error when the target is 4.0" do
      skip_on_prism1

      expect(run_on(source, target_ruby: "4.0")).not_to include("dynamic constant assignment")
      expect(run_on(source, target_ruby: "4.1")).to include("dynamic constant assignment")
    end

    it "does the same in a worker" do
      skip_on_prism1

      expect(run_on(source, target_ruby: "4.0", workers: 1)).not_to include("dynamic constant assignment")
      expect(run_on(source, target_ruby: "4.1", workers: 1)).to include("dynamic constant assignment")
    end

    it "still reports a plain constant write in a method body" do
      expect(run_on("def a\n  X = 1\nend\n", target_ruby: "4.0")).to eq(["dynamic constant assignment"])
    end
  end
end
