# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require_relative "../../tool/release_lockfile"

# #2754: the release lockfile's generator and the checks it shares with the VS Code extension's managed install
# (editors/vscode/src/releaseLock.ts). The fixture is what `lock` wrote for rigortype 0.4.9; the extension's tests read
# the same files, so a change to what `lock` writes fails here until the fixture both sides check is regenerated.
RSpec.describe "tool/release_lockfile.rb" do
  let(:version) { "0.4.9" }
  let(:fixtures) { File.expand_path("../../editors/vscode/test/fixtures/release-lock", __dir__) }
  let(:names) { ReleaseLockfile.asset_names(version) }
  let(:lockfile) { File.read(File.join(fixtures, names[:lockfile])) }
  let(:gemfile) { File.read(File.join(fixtures, names[:gemfile])) }
  let(:sums) { File.read(File.join(fixtures, names[:sums])) }

  def edit(text, from, to)
    edited = text.sub(from, to)
    raise "the fixture holds no #{from.inspect}" if edited == text

    edited
  end

  def gemfile_problems(text, wanted = version) = ReleaseLockfile.gemfile_problems(text, wanted).join("; ")
  def lockfile_problems(text, wanted = version) = ReleaseLockfile.lockfile_problems(text, wanted)

  describe "the fixture" do
    it "is the Gemfile `lock` writes, and both it and the lockfile pass every check" do
      files = { names[:gemfile] => gemfile, names[:lockfile] => lockfile }
      expect(ReleaseLockfile.gemfile(version, [">= 4.0.0", "< 4.1"])).to eq(gemfile)
      expect(gemfile_problems(gemfile)).to be_empty
      expect(lockfile_problems(lockfile)).to be_empty
      expect(ReleaseLockfile.sums_problems(sums, files)).to be_empty
      expect(ReleaseLockfile.sums(files)).to eq(sums)
    end
  end

  describe ".gemfile" do
    it "writes no ruby line for a gem that requires no Ruby, and that still passes" do
      text = ReleaseLockfile.gemfile(version, [])
      expect(text).not_to match(/^ruby /)
      expect(gemfile_problems(text)).to be_empty
    end
  end

  describe ".gemfile_problems" do
    it "refuses another version, another source, any other line, and a repeat" do
      expect(gemfile_problems(gemfile, "0.5.0")).to match(/unexpected line.*no `gem "rigortype", "= 0.5.0"`/)
      expect(gemfile_problems(edit(gemfile, "https://rubygems.org", "https://gems.example"))).to include("no `source")
      expect(gemfile_problems("#{gemfile}system(\"id\")\n")).to include('unexpected line "system')
      expect(gemfile_problems(edit(gemfile, '"< 4.1"', "RUBY_VERSION"))).to include("unexpected line")
      expect(gemfile_problems(edit(gemfile, '"< 4.1"', '"4.0; system(1)"'))).to include("unexpected line")
      expect(gemfile_problems("#{gemfile}gem \"rigortype\", \"= 0.4.9\"\n")).to include("more than one gem line")
    end
  end

  describe ".lockfile_problems" do
    let(:dependency) { "  rigortype (= 0.4.9)\n" }

    it "refuses a range, an extra dependency or another version" do
      ranged = edit(lockfile, dependency, "  rigortype (~> 0.4)\n")
      expect(lockfile_problems(ranged).join).to include("dependencies are")
      expect(lockfile_problems(edit(lockfile, dependency, "#{dependency}  x\n")).join).to include("dependencies are")
      expect(lockfile_problems(lockfile, "0.5.0").join).to include("no rigortype (0.5.0) among the locked gems")
    end

    it "refuses a source other than rubygems.org" do
      git = "GIT\n  remote: https://example.com/x.git\n  specs:\n    x (1)\n\n#{lockfile}"
      expect(lockfile_problems(git)).to include("a GIT source")
      expect(lockfile_problems(edit(lockfile, "rubygems.org/", "gems.example/")).join).to include("the remotes are")
    end

    it "refuses a gem without a SHA256 checksum, and a lockfile without CHECKSUMS" do
      no_prism = edit(lockfile, /^  prism \(1\.9\.0\) sha256=.*\n/, "")
      expect(lockfile_problems(no_prism)).to eq(["no SHA256 checksum for prism (1.9.0)"])
      sha512 = edit(lockfile, "sha256=7b530c", "sha512=7b530c")
      expect(lockfile_problems(sha512)).to eq(["no SHA256 checksum for prism (1.9.0)"])
      short = edit(lockfile, /sha256=7b530c\h+/, "sha256=7b530c")
      expect(lockfile_problems(short)).to eq(["no SHA256 checksum for prism (1.9.0)"])
      expect(lockfile_problems(edit(lockfile, /CHECKSUMS\n(  .*\n)+/, ""))).to eq(["no CHECKSUMS section"])
    end

    it "refuses a repeated section and text before the first" do
      expect(lockfile_problems("#{lockfile}\nDEPENDENCIES\n  x\n").join).to include("not a lockfile")
      expect(lockfile_problems("  stray\n#{lockfile}").join).to include("not a lockfile")
    end
  end

  describe ".sums_problems" do
    it "names a file left out and a file that changed" do
      files = { names[:gemfile] => gemfile, names[:lockfile] => lockfile }
      expect(ReleaseLockfile.sums_problems(sums.lines.first, files)).to eq(["#{names[:lockfile]} is not listed"])
      changed = files.merge(names[:gemfile] => "#{gemfile}\n")
      expect(ReleaseLockfile.sums_problems(sums, changed)).to eq(["#{names[:gemfile]} does not match its SHA256"])
    end
  end

  describe "rubygems.org's answer" do
    let(:versions) do
      [
        { "number" => "0.5.0.rc1", "platform" => "ruby", "prerelease" => true, "ruby_version" => ">= 4.0.0" },
        { "number" => "0.4.10", "platform" => "java", "ruby_version" => ">= 3.0", "sha" => "cd" },
        { "number" => "0.4.10", "platform" => "ruby", "ruby_version" => ">= 4.0.0, < 4.1", "sha" => "ab" },
        { "number" => "0.4.9", "platform" => "ruby", "ruby_version" => ">= 0" }
      ]
    end
    let(:fetch) { -> { versions } }

    it "reads the ruby-platform gem's Ruby requirement and SHA, and drops a requirement of any Ruby" do
      expect(ReleaseLockfile.published("0.4.10", fetch: fetch)).to eq([[">= 4.0.0", "< 4.1"], "ab"])
      expect(ReleaseLockfile.published("0.4.9", fetch: fetch)).to eq([[], nil])
      expect(ReleaseLockfile.published("9.9.9", fetch: fetch)).to be_nil
    end

    it "takes the newest release by number, never a prerelease" do
      expect(ReleaseLockfile.latest_release(fetch: fetch)).to eq("0.4.10")
    end
  end

  describe ".lock" do
    it "exits 75, writing nothing, while rubygems.org does not list the version" do
      allow(ReleaseLockfile).to receive(:fetch_versions).and_return([])
      Dir.mktmpdir do |dir|
        status = nil
        expect { status = ReleaseLockfile.lock(out: dir, version: "9.9.9") }.to output(/not on rubygems/).to_stderr
        expect(status).to eq(75)
        expect(Dir.children(dir)).to be_empty
      end
    end
  end

  describe ".main" do
    def main(*argv)
      status = nil
      expect { status = ReleaseLockfile.main(argv) }.to output(yield).to_stderr
      status
    end

    it "refuses a version that is not X.Y.Z, and an unknown command or argument" do
      expect(main("lock", "--out", "x", "--version", "0.5") { /not a release version/ }).to eq(2)
      expect(main("publish") { /unknown command/ }).to eq(2)
      expect(main("lock", "--force") { /unknown argument/ }).to eq(2)
    end

    it "verify reports the files that do not check out, before installing anything" do
      allow(ReleaseLockfile).to receive(:bundle)
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, names[:gemfile]), gemfile)
        File.write(File.join(dir, names[:lockfile]), edit(lockfile, "prism (1.9.0)", "prism (1.8.0)"))
        File.write(File.join(dir, names[:sums]), sums)
        expect(main("verify", "--dir", dir, "--version", version) do
          /Gemfile\.lock does not match its SHA256/
        end).to eq(1)
      end
      expect(ReleaseLockfile).not_to have_received(:bundle)
    end
  end
end
