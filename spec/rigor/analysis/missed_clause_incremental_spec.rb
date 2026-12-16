# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

# Issue #3773 S3 — what a missed lookup does at a `when` clause (`ExpressionTyper::MissedClause`) reads nothing another
# file decides without an ADR-46 edge. The oracle is a full `--no-cache` run of the same tree.
RSpec.describe "a missed case subject — incremental" do
  def configuration(dir) = Rigor::Configuration.new("paths" => [dir])

  def shared_environment = (@shared_environment ||= Rigor::Environment.for_project)

  def dumps(diagnostics) = diagnostics.select { |d| d.rule == "dump.type" }.map(&:message)

  def full_run(dir)
    runner = Rigor::Analysis::Runner.new(configuration: configuration(dir), cache_store: nil,
                                         environment: shared_environment)
    dumps(guarded_run(runner).diagnostics)
  end

  # The reader's dump before `other.rb` changes from `from` to `to` (nil for no file), the warm one after, the cold one.
  def transition(test, from, to)
    Dir.mktmpdir do |dir|
      other = File.join(dir, "other.rb")
      File.write(File.join(dir, "reader.rb"),
                 "class Reader < Up\n  def m\n    v = ARGV.first\n    " \
                 "Rigor.dump_type(case v when String then 1 when #{test} then 2 else 3 end)\n  end\nend\n")
      File.write(File.join(dir, "keep.rb"), "class Up\nend\nclass Mine\nend\nmodule Mix\nend\n")
      File.write(other, from) if from
      session = Rigor::Analysis::IncrementalSession.new(configuration: configuration(dir), paths: [dir],
                                                        environment: shared_environment)
      before = dumps(guarded_baseline(session))
      to ? File.write(other, to) : File.delete(other)
      [before, dumps(guarded_recheck(session).diagnostics), full_run(dir)]
    end
  end

  # label => [test, the other file, the dump without it, the dump with it]
  {
    "a module mixed into NilClass" => ["Mix", "class NilClass\n  include Mix\nend\n", "1", "1"],
    "a project class given an ===" => ["Mine", "def Mine.===(other) = true\n", "1", "1"],
    "a core class given an ===" => ["Integer", "class Integer\n  def self.===(other) = true\nend\n", "1 | 3", "1"],
    "a core name shadowed by a project class" => ["Integer", "class Reader::Integer\nend\n", "1 | 3", "1"],
    "a core name shadowed through an ancestor" =>
      ["Integer", "class Up\n  class Integer\n  end\nend\n", "1 | 3", "1"],
    "a constant another file assigns" => ["LIMIT", "LIMIT = 1\n", "1", "1"]
  }.each do |label, (test, other, without, with)|
    it "answers as a full run does when #{label} appears and goes" do
      expect(transition(test, nil, other)).to eq([without, with, with].map { |type| ["dump_type: #{type}"] })
      expect(transition(test, other, nil)).to eq([with, without, without].map { |type| ["dump_type: #{type}"] })
    end
  end
end
