# frozen_string_literal: true

require "rigor"
require "rigor/analysis/runner"
require "tmpdir"

# Issue #4440 — Ruby builds the Array of `*rest` and the Hash of `**opts` anew on every call, so a method that mutates
# one changes nothing its caller holds. The ownership rule read every parameter as the caller's object and reported
# `writes-args`. A write into one now carries no label until the method hands the container on, and keeps `writes-args`
# after that.
RSpec.describe "the owner of a splat parameter's container" do
  # `[proven labels, whether an unknown-ownership taint is present]` for `C#m`.
  def ownership(definition)
    data = { "paths" => ["lib"], "parallel" => { "workers" => 0 }, "effects" => {} }
    configuration = Rigor::Configuration.new(Rigor::Configuration::DEFAULTS.merge(data))
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        Dir.mkdir("lib")
        File.write("lib/c.rb", "class C\n#{definition}\nend\n")
        runner = Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil)
        guarded_run(runner, ["lib"])
        entry = runner.effect_table["C#m"]
        [entry.proven.to_a, entry.causes.any? { |cause, _| cause == "unknown-ownership" }]
      end
    end
  end

  {
    "**opts" => "def m(**opts)\nopts[:a] = 1\nnil\nend",
    "*rest" => "def m(*rest)\nrest[0] = 1\nnil\nend",
    "**opts, deleted from under a Hash guard" => "def m(**opts)\nopts.delete(:a) if opts.is_a?(Hash)\nnil\nend",
    "**opts, by ||=" => "def m(**opts)\nopts[:a] ||= 1\nnil\nend",
    "**opts, passed on as a splat" => "def m(**opts)\nopts[:a] = 1\nother(**opts)\nend\ndef other(**) = nil",
    "**opts, by +=" => "def m(**opts)\nopts[:a] += 1\nnil\nend",
    "**opts, by &&=" => "def m(**opts)\nopts[:a] &&= 1\nnil\nend",
    "**opts, through an attribute" => "def m(**opts)\nopts.default = 1\nnil\nend",
    "**opts, through an attribute by ||=" => "def m(**opts)\nopts.default ||= 1\nnil\nend",
    "**opts, through an attribute by &&=" => "def m(**opts)\nopts.default &&= 1\nnil\nend",
    "**opts, through an attribute by +=" => "def m(**opts)\nopts.default += 1\nnil\nend",
    "*rest, passed on as a splat" => "def m(*rest)\nrest[0] = 1\nother(*rest)\nend\ndef other(*) = nil",
    "**opts, passed to a call afterwards" => "def m(**opts)\nopts[:a] = 1\nother(opts)\nend\ndef other(_) = nil",
    "**opts, returned afterwards" => "def m(**opts)\nopts[:a] = 1\nopts\nend",
    "**opts, reassigned afterwards" => "def m(**opts)\nopts[:a] = 1\nopts = @given\nopts\nend",
    "**opts, inside a block" => "def m(**opts)\n[1].each { opts[:a] = 1 }\nnil\nend",
    "**opts, reassigned from a copy" => "def m(**opts)\nopts = opts.dup\nopts[:a] = 1\nnil\nend"
  }.each do |shape, definition|
    it "reports no effect for a write into #{shape}" do
      expect(ownership(definition)).to eq([[], false])
    end
  end

  {
    "a positional parameter" => "opts",
    "an optional parameter" => "opts = {}",
    "a keyword parameter" => "opts:",
    "an optional keyword parameter" => "opts: {}"
  }.each do |kind, parameter|
    it "still reports writes-args for #{kind}" do
      expect(ownership("def m(#{parameter})\nopts[:a] = 1\nnil\nend")).to eq([["writes-args"], false])
    end
  end

  it "does not claim an element of the container, which is the caller's object" do
    expect(ownership("def m(*rest)\nrest[0][:a] = 1\nnil\nend")).to eq([[], true])
  end

  {
    "stored in an instance variable" => "@kept = opts",
    "stored in an instance variable by ||=" => "@kept ||= opts",
    "stored from a conditional" => "@kept ||= (opts.empty? ? nil : opts)",
    "stored from a closure" => "@kept ||= -> { opts }",
    "stored in an attribute by ||=" => "self.kept ||= opts",
    "stored under an index by ||=" => "@kept[:a] ||= opts",
    "copied to another local" => "copy = nil\ncopy ||= opts\n@kept ||= copy",
    "bound by a pattern" => "opts => copy\n@kept ||= copy",
    "yielded" => "yield opts",
    "passed to super" => "super(opts)",
    "passed to a call" => "other(opts)",
    "reassigned from an object it does not own" => "opts = @given",
    "reassigned by ||=" => "opts ||= @given",
    "reassigned by &&=" => "opts &&= @given",
    "reassigned by an operator" => "opts += @given",
    "reassigned in a multiple assignment" => "opts, x = @given, 1\nx",
    "shadowed by a block parameter" => "[@given].each { |opts| opts[:b] = 1 }",
    "shadowed by an optional block parameter" => "[@given].each { |opts = nil| opts[:b] = 1 }",
    "shadowed by a required block keyword" => "@given.each { |opts:| opts[:b] = 1 }",
    "shadowed by an optional block keyword" => "@given.each { |opts: nil| opts[:b] = 1 }",
    "shadowed by a block's block parameter" => "@given.each { |&opts| opts.kept = 1 }"
  }.each do |shape, statement|
    it "keeps writes-args for a container that is #{shape}" do
      labels, = ownership("def m(**opts)\n#{statement}\nopts[:a] = 1\nnil\nend")

      expect(labels).to include("writes-args")
    end
  end

  {
    "in the statement that hands it on" => "opts[:a] = other(opts)",
    "guarded by a condition that hands it on" => "opts[:a] = 1 if other(opts)",
    "guarded by an unless that hands it on" => "opts[:a] = 1 unless other(opts)",
    "earlier in a loop that hands it on" => "while @more\nopts[:a] = 1\nother(opts)\nend",
    "earlier in a block that hands it on" => "[1, 2].each { opts[:a] = 1\nother(opts) }",
    "earlier in a body that retries" => "begin\nopts[:a] = 1\nother(opts)\nrescue StandardError\nretry\nend",
    "between two statements that hand it on" => "other(opts)\nopts[:a] = 1\nother(opts)",
    "earlier in an until loop that hands it on" => "until @done\nopts[:a] = 1\nother(opts)\nend",
    "earlier in a for loop that hands it on" => "for x in [1, 2]\nopts[:a] = x\nother(opts)\nend",
    "in a loop around the loop that hands it on" =>
      "while @more\nopts[:a] = 1\nwhile @again\nother(opts)\nend\nend",
    "earlier in a loop that reassigns it" => "while @more\nopts[:a] = 1\nopts = @given\nend",
    "whose value is a heredoc that hands it on" => "opts[:a] = <<~TEXT\n  \#{other(opts)}\nTEXT",
    "after a heredoc opens that hands it on" => "text = <<~TEXT; opts[:a] = 1\n  \#{other(opts)}\nTEXT\ntext",
    "after a method is defined on it" => "def opts.hit = other(self)\nopts.hit\nopts[:a] = 1",
    "that runs at exit" => "END { opts[:a] = 1 }\nother(opts)",
    "in a closure written earlier" => "later = -> { opts[:a] = 1 }\nother(opts)\nlater.call"
  }.each do |shape, statements|
    it "keeps writes-args for a write #{shape}" do
      labels, = ownership("def other(_) = nil\ndef m(**opts)\n#{statements}\nnil\nend")

      expect(labels).to include("writes-args")
    end
  end

  it "keeps writes-args when another parameter's default hands the container on" do
    definition = "def other(_) = nil\ndef m(*rest, k: other(rest))\nrest[0] = 1\nk\nend"

    expect(ownership(definition).first).to include("writes-args")
  end

  it "ignores a nested method's own local of the same name" do
    definition = "def m(**opts)\ndef inner(opts) = inner(opts)\nopts[:a] = 1\nnil\nend"

    expect(ownership(definition).first).not_to include("writes-args")
  end

  # An `unknown-ownership` taint turns a memo read in the same method into `writes-this`, which would put a finding on a
  # method that declares `writes-args` and changes no state.
  it "keeps the memo tolerance beside a container that is not private" do
    definition = "def names = @names ||= [1].map(&:to_s)\n" \
                 "def m(**opts)\nyield opts\nopts[:names] = names\nnil\nend"

    expect(ownership(definition)).to eq([%w[writes-args writes-this.memo], false])
  end
end
