# frozen_string_literal: true

# Gates `bin/muse-lane`, which starts one Rigor lane as a Muse Code session in its own worktree and Rex tab.
#
# Each example runs the shipped script in a scratch clone with a stand-in `rex` and `muse` on the path. The
# stand-in `rex` logs its arguments and prints the JSON a real `rex window new --json` prints; nothing
# touches a real Rex server or Muse Code. A worktree for the branch is made with plain git first, so the
# script reuses it instead of calling `nix develop --command bin/rigor-worktree`.

require "spec_helper"
require "fileutils"
require "open3"
require "tmpdir"

RSpec.describe "bin/muse-lane" do
  let(:script) { File.expand_path("../../bin/muse-lane", __dir__) }
  let(:root) { Dir.mktmpdir("muse-lane") }
  let(:work) { File.join(root, "work") }
  let(:stubs) { File.join(root, "stubs") }
  let(:rex_log) { File.join(root, "rex.log") }
  let(:brief) { File.join(root, "brief.md") }
  let(:claim_log) { File.join(root, "claims.log") }

  after { FileUtils.rm_rf(root) }

  def git(dir, *args)
    out, status = Bundler.with_unbundled_env { Open3.capture2e("git", *args, chdir: dir) }
    raise "git #{args.join(' ')} failed in #{dir}:\n#{out}" unless status.success?

    out.strip
  end

  def stand_in(name, body)
    path = File.join(stubs, name)
    File.write(path, "#!/usr/bin/env bash\n#{body}")
    FileUtils.chmod(0o755, path)
  end

  def set_up
    FileUtils.mkdir_p([work, stubs])
    git(work, "init", "--quiet", "-b", "master")
    git(work, "config", "user.name", "Muse Lane Spec")
    git(work, "config", "user.email", "muse-lane@example.invalid")
    File.write(File.join(work, "f"), "x")
    git(work, "add", "f")
    git(work, "commit", "--quiet", "-m", "Seed")
    File.write(brief, "Do the thing.\n")
    stand_in("muse", "exit 0\n")
    stand_in_gh
    stand_in_claim_tool
    stand_in("rex", <<~SH)
      printf '%s\\n' "$*" >> #{rex_log}
      case $1 in
        window) [[ -f #{File.join(root, 'rex-json')} ]] && { cat #{File.join(root, 'rex-json')}; exit 0; }
                printf '{\\n  "window_id": "window:w1",\\n  "block_ids": [\\n    "block:b1"\\n  ]\\n}\\n' ;;
        capture) printf 'Do you trust this workspace?\\n' ;;
      esac
    SH
  end

  def stand_in_gh
    stand_in("gh", <<~SH)
      # A stand-in `gh pr view <n> --json <field>`: the head, the base, the closing issues and the files
      # (the files come from `.gh-files`, one path per line, when present).
      printf '%s\\n' "$*" >> #{File.join(root, 'gh.log')}
      case "$*" in
        *headRefOid*) cat #{File.join(root, 'gh-head')} 2>/dev/null || echo aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa ;;
        *baseRefOid*) echo bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb ;;
        *closingIssuesReferences*) echo "12 13" ;;
        *files*) cat #{File.join(root, 'gh-files')} 2>/dev/null || true ;;
      esac
    SH
  end

  def stand_in_claim_tool
    # A stand-in claim tool in the scratch clone: it logs `session: args` and exits 10 when `held` exists.
    FileUtils.mkdir_p(File.join(work, "bin"))
    File.write(File.join(work, "bin", "rigor-claim"), <<~SH)
      #!/usr/bin/env bash
      printf '%s: %s\\n' "$RIGOR_CLAIM_SESSION" "$*" >> #{claim_log}
      printf '%s\\n' "pid=${CLAUDE_PID:-} host=${CLAUDE_CODE_HOST_SESSION_ID:-}" >> #{claim_log}.env
      [[ ($1 == take || $1 == check) && -f #{File.join(root, 'held')} ]] && exit 10
      exit 0
    SH
    FileUtils.chmod(0o755, File.join(work, "bin", "rigor-claim"))
  end

  def add_worktree(slug)
    wt_root = File.join(root, "wt")
    FileUtils.mkdir_p(wt_root)
    git(work, "worktree", "add", "--quiet", "-b", slug, File.join(wt_root, slug))
    File.join(wt_root, slug)
  end

  def run_script(*)
    env = { "PATH" => "#{stubs}:#{ENV.fetch('PATH')}", "REX_BIN" => File.join(stubs, "rex"),
            "RIGOR_WT_ROOT" => File.join(root, "wt"), "RIGOR_MUSE_SETTLE" => "0",
            "CLAUDE_PID" => "4242", "CLAUDE_CODE_HOST_SESSION_ID" => "coordinator-host" }
    Bundler.with_unbundled_env { Open3.capture3(env, script, *, chdir: work, stdin_data: "") }
  end

  before { set_up }

  it "plans without claiming, creating or starting anything under --dry-run" do
    out, _err, status = run_script("--dry-run", "--issue", "7", "--pr", "9", "feature/x", brief)

    expect(status.exitstatus).to eq(0)
    expect(out).to include("worktree   : ", "/wt/feature-x", "Do the thing.", "issues 7, PRs 9")
    expect(File.exist?(rex_log)).to be(false)
    expect(File.exist?(File.join(root, "wt", "feature-x"))).to be(false)
  end

  it "opens a tab in the worktree with the session id in its environment and reports the trust prompt" do
    worktree = File.realpath(add_worktree("feature-x"))
    out, err, status = run_script("--model", "muse-test", "--effort", "low", "feature-x", brief,
                                  "--", "--sandbox-network", "restricted")

    expect(status.exitstatus).to eq(0)
    line = File.readlines(rex_log).grep(/\Awindow new/).first
    expect(line).to include("window new feature-x -c #{worktree}", "--env RIGOR_CLAIM_SESSION=muse-feature-x-",
                            "muse --model muse-test --reasoning-effort low --sandbox-network restricted")
    expect(out).to include("window  window:w1", "block   block:b1")
    expect(err).to include("waits for \"Trust and continue\"")
  end

  it "plans a reviewer for a PR on the strong model, read-only, with the PR's head and issues" do
    File.write(brief, "Edge: an empty tuple.\n")
    out, _err, status = run_script("--review", "55", "--dry-run", brief)

    expect(status.exitstatus).to eq(0)
    expect(out).to include("worktree   : ", "/wt/review-55", "PR 55 at head #{'a' * 40} (base #{'b' * 40})",
                           "muse --model muse-wonder-1.0", "the issues it closes: 12 13",
                           "Load the rigor-reviewer skill first", "make no edits, pushes or comments",
                           "Severe N | Moderate N | Minor N | Nit N", "Edge: an empty tuple.")
    expect(out).not_to include("origin/master:.claude/skills/rigor-reviewer/SKILL.md` and do not load")
  end

  it "tells the reviewer to read the contract from origin/master when the PR edits it" do
    File.write(File.join(root, "gh-files"), "lib/x.rb\n.claude/skills/rigor-reviewer/SKILL.md\n")
    out, _err, status = run_script("--review", "55", "--dry-run")

    expect(status.exitstatus).to eq(0)
    expect(out).to include("contract   : edited by the PR", "and do not load the skill from this tree")
  end

  it "claims every number under the session id before it opens the tab, with a distinct id per launch" do
    add_worktree("feature-x")
    stand_in("date", "echo 1700000000")
    _out, _err, status = run_script("--issue", "7", "--pr", "9", "feature-x", brief)
    _out, _err, again = run_script("--issue", "8", "feature-x", brief)

    expect([status.exitstatus, again.exitstatus]).to eq([0, 0])
    claims = File.readlines(claim_log).map(&:strip)
    expect(claims.map { |l| l.sub(/\A[^:]+: /, "").sub(%r{ in /\S+/wt/feature-x\z}, " in WT") })
      .to eq(["take 7 --note muse-lane feature-x in WT", "take --pr 9 --note muse-lane feature-x in WT",
              "take 8 --note muse-lane feature-x in WT"])
    sessions = File.readlines(rex_log).grep(/\Awindow new/).map { |l| l[/RIGOR_CLAIM_SESSION=(\S+)/, 1] }
    expect(sessions.uniq.size).to eq(2)
    expect(claims.first).to start_with("#{sessions.first}: ")
  end

  it "stops at a held number without opening a tab and drops what it took" do
    add_worktree("feature-x")
    FileUtils.touch(File.join(root, "held"))
    _out, _err, status = run_script("--issue", "7", "feature-x", brief)

    expect(status.exitstatus).to eq(10)
    expect(File.exist?(rex_log)).to be(false)
    expect(File.readlines(claim_log).last).to include("drop --mine")
  end

  it "refuses to reuse a worktree that is on another branch sharing the slug" do
    add_worktree("feature-x")
    _out, err, status = run_script("feature/x", brief)

    expect(status.exitstatus).to eq(2)
    expect(err).to include("is not on branch feature/x")
    expect(File.exist?(rex_log)).to be(false)
  end

  context "when starting a reviewer for real" do
    let(:head) { git(work, "rev-parse", "HEAD") }

    before do
      origin = File.join(root, "origin.git")
      git(root, "init", "--quiet", "--bare", origin)
      git(work, "remote", "add", "origin", origin)
      git(work, "push", "--quiet", "origin", "HEAD:refs/pull/55/head")
      File.write(File.join(root, "gh-head"), head)
      FileUtils.mkdir_p(File.join(work, "vendor", "bundle"))
      File.write(File.join(work, "vendor", "bundle", "marker"), "gem")
    end

    it "cuts a detached worktree at the head, clones the bundle, and only checks the PR claim" do
      _out, _err, status = run_script("--review", "55")
      worktree = File.join(root, "wt", "review-55")

      expect(status.exitstatus).to eq(0)
      expect(git(worktree, "rev-parse", "HEAD")).to eq(head)
      expect(File.read(File.join(worktree, "vendor", "bundle", "marker"))).to eq("gem")
      expect(File.read(File.join(root, "rex.log"))).not_to include("RIGOR_CLAIM_SESSION")
      expect(File.read(claim_log)).to include("check --pr 55")
      expect(File.read(claim_log)).not_to include("take")
    end

    it "prints no release command for a reviewer, which holds nothing" do
      out, _err, status = run_script("--review", "55")

      expect(status.exitstatus).to eq(0)
      expect(out).not_to include("release :")
    end

    it "refuses, without a worktree or a tab, when another session holds the PR" do
      FileUtils.touch(File.join(root, "held"))
      _out, _err, status = run_script("--review", "55")

      expect(status.exitstatus).to eq(10)
      expect(File.exist?(File.join(root, "wt", "review-55"))).to be(false)
      expect(File.exist?(rex_log)).to be(false)
    end

    it "refuses to reuse a review worktree that is on a branch or has tracked changes" do
      run_script("--review", "55")
      worktree = File.join(root, "wt", "review-55")
      File.write(File.join(worktree, "f"), "changed")
      _out, err, status = run_script("--review", "55")

      expect([status.exitstatus, err]).to match([2, include("has tracked changes")])

      git(worktree, "checkout", "--quiet", "--", "f")
      git(worktree, "checkout", "--quiet", "-b", "side")
      _out, err, status = run_script("--review", "55")

      expect([status.exitstatus, err]).to match([2, include("on a branch, not detached")])
    end

    it "refuses to reuse a review worktree at a stale head or without its bundle" do
      run_script("--review", "55")
      worktree = File.join(root, "wt", "review-55")
      FileUtils.rm_rf(File.join(worktree, "vendor", "bundle"))
      _out, err, status = run_script("--review", "55")

      expect(status.exitstatus).to eq(2)
      expect(err).to include("has no vendor/bundle")

      File.write(File.join(work, "g"), "y")
      git(work, "add", "g")
      git(work, "commit", "--quiet", "-m", "Next")
      File.write(File.join(root, "gh-head"), git(work, "rev-parse", "HEAD"))
      git(work, "push", "--quiet", "origin", "HEAD:refs/pull/55/head")
      _out, err, status = run_script("--review", "55")

      expect(status.exitstatus).to eq(2)
      expect(err).to include("another head")
    end
  end

  it "refuses an edge-case path that is not a file" do
    _out, err, status = run_script("--review", "55", "--dry-run", root)

    expect(status.exitstatus).to eq(2)
    expect(err).to include("file not readable")
  end

  it "plans without rex or muse installed under --dry-run" do
    env = { "PATH" => "/usr/bin:/bin", "REX_BIN" => "/nonexistent/rex", "RIGOR_WT_ROOT" => File.join(root, "wt") }
    out, err, status = Bundler.with_unbundled_env do
      Open3.capture3(env, script, "--dry-run", "feature", brief, chdir: work, stdin_data: "")
    end

    expect(status.exitstatus).to eq(0), err
    expect(out).to include("rex        : (not found)")
  end

  it "keeps the claims when the tab is open but its ids cannot be read" do
    add_worktree("feature-x")
    File.write(File.join(root, "rex-json"), %({"window_id": "w1", "block_ids": ["b1"]}\n))
    _out, err, status = run_script("--issue", "7", "feature-x", brief)

    expect(status.exitstatus).to eq(2)
    expect(err).to include("could not read the window and block ids")
    expect(File.readlines(claim_log).grep(/drop/)).to be_empty
  end

  it "tells a lane to claim its own PR, to load the rigor-lane skill, and names the claimed numbers" do
    out, _err, status = run_script("--dry-run", "--issue", "7", "feature-x", brief)

    expect(status.exitstatus).to eq(0)
    expect(out).to include("Load the rigor-lane skill first", "Take the claim for the pull request you open",
                           "claimed for session muse-feature-x-", ": issues 7.")
  end

  it "plans under the macOS bash 3.2, whatever quotes and parentheses the brief holds" do
    skip "no /bin/bash" unless File.executable?("/bin/bash")

    File.write(brief, "It's a (tricky) `brief` with \"quotes\" and $HOME.\n")
    env = { "PATH" => "#{stubs}:#{ENV.fetch('PATH')}", "RIGOR_WT_ROOT" => File.join(root, "wt") }
    out, err, status = Bundler.with_unbundled_env do
      Open3.capture3(env, "/bin/bash", script, "--dry-run", "feature", brief, chdir: work, stdin_data: "")
    end

    expect(status.exitstatus).to eq(0), err
    expect(out).to include("It's a (tricky) `brief` with \"quotes\" and $HOME.")
  end

  it "prints its usage and exits 0 for --help" do
    out, err, status = run_script("--help")

    expect(status.exitstatus).to eq(0)
    expect(out + err).to include("bin/muse-lane [options] <branch> <brief-file>")
  end

  it "does not record the coordinator's pid or host id in a lane's claim" do
    add_worktree("feature-x")
    _out, _err, status = run_script("--issue", "7", "feature-x", brief)

    expect(status.exitstatus).to eq(0)
    expect(File.read("#{claim_log}.env")).to eq("pid= host=\n")
  end

  it "reads every page of the PR's files, not the first 100" do
    _out, _err, status = run_script("--review", "55", "--dry-run")

    expect(status.exitstatus).to eq(0)
    expect(File.read(File.join(root, "gh.log"))).to include("api repos/{owner}/{repo}/pulls/55/files --paginate")
  end

  it "tells a reviewer the PR is the coordinator's, not its own" do
    out, _err, status = run_script("--review", "55", "--dry-run")

    expect(status.exitstatus).to eq(0)
    expect(out).to include("is held by the coordinator for this round, or by nobody")
    expect(out).not_to include("was claimed for session")
  end

  it "says where the PR claim should come from when another session holds it" do
    FileUtils.touch(File.join(root, "held"))
    _out, err, status = run_script("--review", "55")

    expect(status.exitstatus).to eq(10)
    expect(err).to include("export RIGOR_CLAIM_SESSION=<its id>")
  end

  it "refuses what it cannot run" do
    [[], ["-bad", brief], ["feature", File.join(root, "missing.md")], ["--issue", "007", "feature", brief],
     ["--bogus", "feature", brief], ["--review", "55", "--pr", "7"], ["--review", "x"]].each do |args|
      _out, _err, status = run_script(*args)
      expect(status.exitstatus).to eq(2), "expected exit 2 for #{args.inspect}"
    end
  end
end
