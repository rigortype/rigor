# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"
require "rigor/language_server"

# #143 S4 (issue #3564) — go to definition's per-file facts, kept between requests by the file's digest.
RSpec.describe Rigor::LanguageServer::CorpusCache do
  let(:dir) { File.realpath(Dir.mktmpdir("rigor-corpus-cache-")) }
  let(:cache) { described_class.new }
  let(:reads) { [] }

  after { FileUtils.rm_rf(dir) }

  def facts(path, bytes = nil)
    cache.facts(path, bytes) do |read|
      reads << read
      read.upcase
    end
  end

  it "computes a file's facts once while it is unchanged, and again when its bytes change" do
    path = File.join(dir, "a.rb")
    File.write(path, "one")
    allow(File).to receive(:read).and_call_original

    expect([facts(path), facts(path)]).to eq(%w[ONE ONE])
    expect(File).to have_received(:read).with(path).once
    File.write(path, "two!")
    expect(facts(path)).to eq("TWO!")
    expect(reads).to eq(%w[one two!])
  end

  it "keeps the facts where only the file's time moves, and keys an open document by its bytes" do
    path = File.join(dir, "a.rb")
    File.write(path, "one")
    facts(path)
    File.utime(Time.now + 60, Time.now + 60, path)

    expect(facts(path)).to eq("ONE")
    expect([facts(path, "buffer"), facts(path, "buffer"), facts(path, "edited")]).to eq(%w[BUFFER BUFFER EDITED])
    expect(reads).to eq(%w[one buffer edited])
  end

  it "keys the facts by the Ruby version they were read for" do
    path = File.join(dir, "a.rb")
    File.write(path, "one")

    expect([cache.facts(path, nil, "3.3") { "old" }, cache.facts(path, nil, "3.4") { "new" }]).to eq(%w[old new])
  end

  # A rewrite that keeps the size and restores the modification time moves the change time and nothing else.
  it "reads a file again when only its change time shows the rewrite" do
    path = File.join(dir, "a.rb")
    stamp = Time.at(Time.now.to_i - 60, 123_456_789, :nsec)
    File.write(path, "one")
    File.utime(stamp, stamp, path)
    facts(path)
    File.write(path, "two")
    File.utime(stamp, stamp, path)

    expect(facts(path)).to eq("TWO")
  end

  # What a filesystem that keeps whole seconds answers for two same-size writes in one second: one tuple. The stat
  # the cache reads is held at the first one, since this filesystem's change time would move.
  def facts_across_an_unmoved_tuple(mtime)
    path = File.join(dir, "a.rb")
    File.write(path, "one")
    File.utime(mtime, mtime, path)
    unmoved = File.stat(path)
    allow(File).to receive(:stat).and_call_original
    allow(File).to receive(:stat).with(path).and_return(unmoved)
    before = facts(path)
    File.write(path, "two")
    [before, facts(path)]
  end

  it "reads a file with a whole-second modification time on every call" do
    expect(facts_across_an_unmoved_tuple(Time.at(Time.now.to_i - 60))).to eq(%w[ONE TWO])
  end

  it "trusts an unmoved tuple whose modification time is not a whole second" do
    expect(facts_across_an_unmoved_tuple(Time.at(Time.now.to_i - 60, 123_456_789, :nsec))).to eq(%w[ONE ONE])
  end

  it "trusts no tuple under digest validation" do
    fractional = Time.at(Time.now.to_i - 60, 123_456_789, :nsec)
    answers = Rigor::Cache::FileDigest.with_run(strict: true) { facts_across_an_unmoved_tuple(fractional) }

    expect(answers).to eq(%w[ONE TWO])
  end

  it "answers nil for a file it cannot read" do
    expect(facts(File.join(dir, "missing.rb"))).to be_nil
  end
end
