# frozen_string_literal: true

require "fileutils"
require "tmpdir"

require "rigor/language_server/mixin_scans"
require "rigor/references/occurrence_scan"

RSpec.describe Rigor::LanguageServer::MixinScans do
  subject(:scans) { described_class.new }

  # The bytes of every scan run, in order.
  let(:scanned) { [] }

  around { |example| Dir.mktmpdir("rigor-mixin-scans") { |dir| Dir.chdir(dir) { example.run } } }

  before do
    allow(Rigor::References::MixinScan).to receive(:scan).and_wrap_original do |original, bytes, **options|
      scanned << bytes
      original.call(bytes, **options)
    end
  end

  def write(path, source)
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, source)
  end

  # What each file opens. A new scanner each time, as each request makes one.
  def opened(ruby_version: "4.0")
    scanner = Rigor::References::OccurrenceScan.new(File.realpath("."), ruby_version: ruby_version)
    scans.of(scanner, ruby_version: ruby_version).map(&:opened)
  end

  it "answers one scan per Ruby file, in the scanner's order, and runs none again while no file moves" do
    write("a.rb", "x.extend(Loud)\n")
    write("b.rb", "x.extend(Quiet)\n")

    expect([opened, opened]).to eq([[["Loud"], ["Quiet"]]] * 2)
    expect(scanned.size).to eq(2)
  end

  it "answers for every file of the same bytes from one scan" do
    write("a.rb", "x.extend(Loud)\n")
    write("b.rb", "x.extend(Loud)\n")

    expect(opened).to eq([["Loud"], ["Loud"]])
    expect(scanned.size).to eq(1)
  end

  it "scans an edited file and no other" do
    write("a.rb", "x.extend(Loud)\n")
    write("b.rb", "x.extend(Quiet)\n")
    opened
    write("a.rb", "x.extend(Calm)\n")

    expect(opened).to eq([["Calm"], ["Quiet"]])
    expect(scanned.last(2)).to eq(["x.extend(Quiet)\n", "x.extend(Calm)\n"])
  end

  it "keeps no scan of bytes the last corpus did not hold" do
    write("a.rb", "x.extend(Loud)\n")
    opened
    write("a.rb", "x.extend(Calm)\n")
    opened
    write("a.rb", "x.extend(Loud)\n")

    expect(opened).to eq([["Loud"]])
    expect(scanned.size).to eq(3)
  end

  it "scans again for another target Ruby" do
    write("a.rb", "def f(&) = x.extend(Loud, &)\n")
    before = scans.of(Rigor::References::OccurrenceScan.new(File.realpath(".")), ruby_version: "4.0")
    after = scans.of(Rigor::References::OccurrenceScan.new(File.realpath(".")), ruby_version: "3.4")

    expect([before, after].map { |found| found.map(&:opened) }).to eq([[["Loud"]], [["Loud"]]])
    expect(scanned.size).to eq(2)
  end
end
