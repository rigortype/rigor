# frozen_string_literal: true

# Gates `bin/dev`, which runs a command in a saved copy of the Flake's dev shell.
#
# A stale copy would run every other gate on the wrong tools without saying so, so what these examples hold
# is when the shell is evaluated again. CI has no Nix: a stand-in `nix` records each evaluation and prints
# a small environment script in place of the real one.

require "spec_helper"
require "fileutils"
require "open3"
require "tmpdir"

RSpec.describe "bin/dev" do
  let(:tmp) { File.realpath(Dir.mktmpdir("bin-dev")) }
  let(:root) { checkout("rigor") }
  let(:cache) { File.join(tmp, "cache", "rigor-dev") }
  let(:log) { File.join(tmp, "nix.log") }
  let(:env) do
    { "PATH" => "#{File.join(tmp, 'stub')}:#{ENV.fetch('PATH')}", "XDG_CACHE_HOME" => File.join(tmp, "cache"),
      "NIX_LOG" => log, "NIX_STORE_STUB" => File.join(tmp, "store-path") }
  end

  before do
    FileUtils.mkdir_p(File.join(tmp, "stub"))
    File.write(log, "")
    File.write(File.join(tmp, "store-path"), "")
    File.write(File.join(tmp, "stub", "nix"), <<~SH)
      #!/usr/bin/env bash
      [[ -z ${NIX_FAIL:-} ]] || { echo "error: stub failure" >&2; exit 1; }
      args="$*"
      while [[ $# -gt 0 ]]; do
        case $1 in
          --profile) profile=$2; shift ;;
          path:*) flake=${1#path:} ;;
        esac
        shift
      done
      echo "$(cd "$flake" && ls *.* | grep -v '^env.sh$' | xargs)" >>"$NIX_LOG"
      ln -sfn "$NIX_STORE_STUB" "$profile"
      echo "BASH='$(command -v bash)'"
      echo "$args" >"$NIX_LOG.args"
      echo "export DEV_SHELL='$(cat "$flake/flake.lock")'"
      echo 'export SEEN_TMPDIR="${TMPDIR-unset}"'
      echo 'export NIX_BUILD_TOP="${BUILD_TOP_STUB-set}"'
    SH
    FileUtils.chmod(0o755, File.join(tmp, "stub", "nix"))
  end

  after { FileUtils.remove_entry(tmp, true) }

  def checkout(name)
    dir = File.join(tmp, name)
    FileUtils.mkdir_p(File.join(dir, "bin"))
    FileUtils.cp(File.expand_path("../../bin/dev", __dir__), File.join(dir, "bin"))
    File.write(File.join(dir, "flake.nix"), "{ }")
    File.write(File.join(dir, "flake.lock"), "lock-1")
    dir
  end

  def dev(*, from: root, with: {}, chdir: tmp)
    Open3.capture3(env.merge(with), File.join(from, "bin/dev"), *, chdir: chdir, stdin_data: "input")
  end

  def evaluations = File.readlines(log, chomp: true)

  it "runs the command in the saved environment, keeping its arguments, directory, stdin and exit status" do
    script = 'printf "%s|" "$DEV_SHELL" "$PWD" "$(cat)" "$@"; exit 7'
    2.times do
      out, _err, status = dev("sh", "-c", script, "sh", "a b", "$x", "")
      expect(out).to eq("lock-1|#{tmp}|input|a b|$x||")
      expect(status.exitstatus).to eq(7)
    end
  end

  it "evaluates once for an unchanged Flake, whatever else changes and whichever checkout asks" do
    dev("true")
    File.write(File.join(root, "edited.rb"), "1")
    dev("true")
    dev("true", from: checkout("worktree"))
    expect(evaluations.size).to eq(1)
  end

  it "evaluates from flake.nix and flake.lock alone, so no other input can go stale" do
    File.write(File.join(root, "other.nix"), "{ }")
    dev("true")
    expect(evaluations).to eq(["flake.lock flake.nix"])
  end

  %w[flake.nix flake.lock].each do |file|
    it "evaluates again when #{file} changes" do
      dev("true")
      File.write(File.join(root, file), "changed")
      dev("true")
      expect(evaluations.size).to eq(2)
    end
  end

  it "uses the environment of the changed lock, then the saved one when the lock is put back" do
    dev("true")
    File.write(File.join(root, "flake.lock"), "lock-2")
    expect(dev("sh", "-c", 'echo "$DEV_SHELL"').first).to eq("lock-2\n")
    File.write(File.join(root, "flake.lock"), "lock-1")
    expect(dev("sh", "-c", 'echo "$DEV_SHELL"').first).to eq("lock-1\n")
    expect(evaluations.size).to eq(2)
  end

  it "evaluates again when the store path its profile points at is gone" do
    dev("true")
    Dir.glob(File.join(cache, "*", "profile")).each { |link| FileUtils.ln_sf(File.join(tmp, "gone"), link) }
    dev("true")
    expect(evaluations.size).to eq(2)
  end

  it "neither runs the command nor saves anything when nix fails" do
    out, err, status = dev("echo", "ran", with: { "NIX_FAIL" => "1" })
    expect(status).not_to be_success
    expect(out).to eq("")
    expect(err).to include("error: stub failure", "could not build the dev shell")
    expect(dev("echo", "ran").first).to eq("ran\n")
  end

  it "does not run the command when the saved script is damaged, even inside a dev shell" do
    dev("true")
    script = Dir.glob(File.join(cache, "*", "env.sh")).first
    whole = File.read(script)
    [whole.lines.first(2).join, "#{whole.lines.first}X='unterminated\n"].each do |damaged|
      File.write(script, damaged)
      out, err, status = dev("echo", "ran", with: { "NIX_BUILD_TOP" => "outer" })
      expect(status).not_to be_success
      expect(out).to eq("")
      expect(err).to include("the command was not run", File.dirname(script))
    end
  end

  it "does not run the command when the shell could not make its temporary directory" do
    out, err, status = dev("echo", "ran", with: { "BUILD_TOP_STUB" => "" })
    expect(status).not_to be_success
    expect(out).to eq("")
    expect(err).to include("check TMPDIR")
  end

  it "saves nothing when the Flake changes while it is being copied" do
    cp = File.join(tmp, "stub", "cp")
    File.write(cp, "#!/bin/sh\nPATH=/usr/bin:/bin cp \"$@\"\nfor d; do :; done\necho changed >\"$d/flake.nix\"\n")
    FileUtils.chmod(0o755, cp)
    out, err, status = dev("echo", "ran")
    expect(status).not_to be_success
    expect(out).to eq("")
    expect(err).to include("changed while it was being read")
    expect(evaluations).to be_empty
  end

  it "asks nix to fail rather than resolve a lock other than the committed one" do
    dev("true")
    expect(File.read("#{log}.args")).to include("--no-update-lock-file")
  end

  it "drops macOS's long per-user TMPDIR, as nix does, and keeps any other" do
    seen = ["/var/folders/x/T", tmp].map do |dir|
      dev("sh", "-c", 'echo "$SEEN_TMPDIR"', with: { "TMPDIR" => dir }).first.chomp
    end
    expect(seen).to eq(["unset", tmp])
  end

  it "works with a cache path that is not a valid URL" do
    odd = File.join(tmp, "o'b #1 50%")
    2.times { expect(dev("echo", "ran", with: { "XDG_CACHE_HOME" => odd }).first).to eq("ran\n") }
    expect(evaluations.size).to eq(1)
    expect(File.read("#{log}.args")[/path:.*/]).to match(%r{\Apath:[\w./-]+\Z})
  end

  it "refuses to run through a link, which would look for the Flake beside the link" do
    link = File.join(tmp, "dev-link")
    File.symlink(File.join(root, "bin/dev"), link)
    out, err, status = Open3.capture3(env, link, "echo", "ran")
    expect(status).not_to be_success
    expect(out).to eq("")
    expect(err).to include("not through a link")
  end

  it "marks a failed build's entry as used, so a later build prunes it" do
    dev("true", with: { "NIX_FAIL" => "1" })
    expect(Dir.glob(File.join(cache, "*", "last-used")).size).to eq(1)
    expect(Dir.glob(File.join(cache, "*", "env.sh*"))).to be_empty
  end

  it "removes an entry unused for 14 days when it builds another, and keeps a recent one" do
    stale = Time.now - (20 * 86_400)
    dev("true")
    old = Dir.children(cache)
    File.utime(stale, stale, File.join(cache, old.first, "last-used"))
    File.write(File.join(root, "flake.lock"), "lock-2")
    dev("true")
    recent = Dir.children(cache)
    expect(recent.size).to eq(1)
    expect(recent).not_to eq(old)

    File.write(File.join(root, "flake.lock"), "lock-3")
    dev("true")
    expect(Dir.children(cache)).to include(*recent)
  end

  it "prints its usage and fails when given no command" do
    out, _err, status = dev
    expect(status.exitstatus).to eq(2)
    expect(out).to include("bin/dev <command>")
    expect(evaluations).to be_empty
  end
end
