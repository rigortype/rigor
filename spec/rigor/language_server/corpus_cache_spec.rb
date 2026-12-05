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

  it "answers nil for a file it cannot read" do
    expect(facts(File.join(dir, "missing.rb"))).to be_nil
  end
end
