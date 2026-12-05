# frozen_string_literal: true

require "spec_helper"
require "stringio"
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
      two = edit(lockfile, "  remote: https://rubygems.org/\n", "  remote: https://rubygems.org/\n  remote: https://x.example/\n")
      expect(lockfile_problems(two).join).to include('the remotes are ["https://rubygems.org/", "https://x.example/"]')
      ["PATH", "PLUGIN SOURCE"].each do |section|
        text = "#{section}\n  remote: ../x\n  specs:\n    x (1)\n\n#{lockfile}"
        expect(lockfile_problems(text)).to include("a #{section} source")
      end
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

    it "reads sha256sum's binary marker" do
      files = { names[:gemfile] => gemfile, names[:lockfile] => lockfile }
      expect(ReleaseLockfile.sums_problems(sums.gsub("  rigortype-", " *rigortype-"), files)).to be_empty
    end
  end

  describe ".bundle_env" do
    around do |example|
      saved = ENV.to_h.slice("BUNDLE_PATH", "BUNDLER_VERSION", "GEM_HOME", "RUBYOPT")
      ENV.update("BUNDLE_PATH" => "vendor", "BUNDLER_VERSION" => "2.0", "GEM_HOME" => "/g", "RUBYOPT" => "-rx")
      example.run
    ensure
      %w[BUNDLE_PATH BUNDLER_VERSION GEM_HOME RUBYOPT].each { |k| saved.key?(k) ? ENV[k] = saved[k] : ENV.delete(k) }
    end

    it "clears every inherited Bundler and RubyGems variable, keeps the running Bundler, and takes extras" do
      env = ReleaseLockfile.bundle_env("/w/Gemfile", "BUNDLE_FROZEN" => "true")
      expect(env.values_at("BUNDLE_PATH", "BUNDLER_VERSION", "GEM_HOME", "RUBYOPT")).to eq([nil] * 4)
      expect(env.keys).to include("BUNDLE_PATH", "BUNDLER_VERSION", "GEM_HOME", "RUBYOPT")
      expect(env).to include("BUNDLE_GEMFILE" => "/w/Gemfile", "BUNDLE_VERSION" => "system", "BUNDLE_FROZEN" => "true",
                             "BUNDLE_IGNORE_CONFIG" => "1")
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

  def write_release(dir, lock_text = lockfile)
    files = { names[:gemfile] => gemfile, names[:lockfile] => lock_text }
    files.merge(names[:sums] => ReleaseLockfile.sums(files)).each { |n, t| File.write(File.join(dir, n), t) }
  end

  # Stands in for Bundler: `lock` writes `lock_text` beside the Gemfile, `install` runs `on_install` with the
  # Gemfile, and `exec` prints `printed`; the command named `failing` fails.
  def stub_bundle(lock_text: lockfile, failing: nil, printed: "rigor #{version}\n", on_install: nil)
    allow(ReleaseLockfile).to receive(:bundle) do |env, *args|
      gemfile_path = env.fetch("BUNDLE_GEMFILE")
      File.write("#{gemfile_path}.lock", lock_text) if args.first == "lock"
      on_install&.call(gemfile_path) if args.first == "install"
      [args.first == "exec" ? printed : "", args.first != failing]
    end
  end

  # Runs the block with $stdout and $stderr captured, and answers what it returns.
  def quietly
    saved = [$stdout, $stderr]
    $stdout = $stderr = StringIO.new
    yield
  ensure
    $stdout, $stderr = saved
  end

  describe ".lock" do
    let(:rigortype_sha) { lockfile[/^  rigortype \(0\.4\.9\) sha256=(\h{64})/, 1] }

    def lock_into(dir, version: "0.4.9", **) = quietly { ReleaseLockfile.lock(out: dir, version: version, **) }

    it "locks every platform, writes the fixture's three files, and ties rigortype to its published SHA256" do
      allow(ReleaseLockfile).to receive(:published).and_return([[">= 4.0.0", "< 4.1"], rigortype_sha])
      stub_bundle
      Dir.mktmpdir do |dir|
        expect(lock_into(dir)).to eq(0)
        expect(names.values.to_h { |n| [n, File.read(File.join(dir, n))] })
          .to eq(names[:gemfile] => gemfile, names[:lockfile] => lockfile, names[:sums] => sums)
      end
      expect(ReleaseLockfile).to have_received(:bundle)
        .with(hash_including("BUNDLE_VERSION" => "system"), "lock", "--add-platform", *ReleaseLockfile::PLATFORMS)
    end

    it "refuses a lockfile whose rigortype checksum is not the one rubygems.org publishes" do
      allow(ReleaseLockfile).to receive(:published).and_return([[">= 4.0.0", "< 4.1"], "0" * 64])
      stub_bundle
      Dir.mktmpdir do |dir|
        status = nil
        expect { status = ReleaseLockfile.lock(out: dir, version: version) }
          .to output(/rigortype's locked checksum is not the published 0{64}/).to_stderr
        expect(status).to eq(1)
        expect(Dir.children(dir)).to be_empty
      end
    end

    it "skips that tie when rubygems.org names no SHA256" do
      allow(ReleaseLockfile).to receive(:published).and_return([[">= 4.0.0", "< 4.1"], nil])
      stub_bundle
      Dir.mktmpdir { |dir| expect(lock_into(dir)).to eq(0) }
    end

    it "exits 75 while Bundler cannot find the version yet, and 1 on any other Bundler failure" do
      allow(ReleaseLockfile).to receive(:published).and_return([[], nil])
      allow(ReleaseLockfile).to receive(:bundle).and_return(["Could not find gem 'rigortype (= 0.4.9)' in", false])
      Dir.mktmpdir { |dir| expect(ReleaseLockfile.lock(out: dir, version: version)).to eq(75) }
      allow(ReleaseLockfile).to receive(:bundle).and_return(["Could not find gem 'tsort (= 9)' in", false])
      Dir.mktmpdir { |dir| expect(ReleaseLockfile.lock(out: dir, version: version)).to eq(1) }
    end

    it "takes the newest release when asked to and the version is unpublished" do
      allow(ReleaseLockfile).to receive(:fetch_versions)
        .and_return([{ "number" => "0.4.9", "platform" => "ruby", "ruby_version" => ">= 4.0.0, < 4.1" }])
      stub_bundle
      Dir.mktmpdir do |dir|
        expect(lock_into(dir, version: "9.9.9", latest_if_unpublished: true)).to eq(0)
        expect(Dir.children(dir).sort).to eq(names.values.sort)
      end
    end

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

  describe ".verify" do
    def verify(**stubs)
      stub_bundle(**stubs)
      Dir.mktmpdir do |dir|
        write_release(dir)
        quietly { ReleaseLockfile.verify(dir: dir, version: version) }
      end
    end

    it "installs the files frozen into a scratch bundle, then runs `rigor version`" do
      expect(verify).to eq(0)
      frozen = hash_including("BUNDLE_FROZEN" => "true", "BUNDLE_VERSION" => "system", "BUNDLE_PATH" => /bundle\z/)
      expect(ReleaseLockfile).to have_received(:bundle).with(frozen, "install").ordered
      expect(ReleaseLockfile).to have_received(:bundle).with(frozen, "exec", "rigor", "version").ordered
    end

    it "fails when the frozen install fails, without running it" do
      expect(verify(failing: "install")).to eq(1)
      expect(ReleaseLockfile).not_to have_received(:bundle).with(anything, "exec", "rigor", "version")
    end

    it "fails when `rigor version` names another version" do
      expect(verify(printed: "rigor 0.4.90\n")).to eq(1)
      expect(verify(printed: "rigor 0.4.8\n")).to eq(1)
    end

    it "fails when the frozen install rewrote the lockfile" do
      expect(verify(on_install: ->(gemfile_path) { File.write("#{gemfile_path}.lock", "rewritten") })).to eq(1)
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
