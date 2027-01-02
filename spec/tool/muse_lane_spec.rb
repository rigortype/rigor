# frozen_string_literal: true

# Gates `bin/muse-lane`, which starts one Rigor lane as a Muse Code session in its own worktree and Rex tab.
#
# Each example runs the shipped script in a scratch clone with a stand-in `rex` and `muse` on the path. The
# stand-in `rex` logs its arguments and prints the JSON a real `rex window new --json` prints; nothing
# touches a real Rex server or Muse Code. A worktree for the branch is made with plain git first, so the
# script reuses it instead of creating one through the Flake.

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
  let(:author) { File.join(root, "author") }

  attr_reader :template, :fork_point, :master_tip, :head

  # The repositories are built once and copied for each example: building them is a score of git commands.
  before(:context) do # rubocop:disable RSpec/BeforeAfterAll -- examples only read the template
    @template = Dir.mktmpdir("muse-lane-template")
    build_repositories(template)
  end

  after(:context) { FileUtils.rm_rf(template) } # rubocop:disable RSpec/BeforeAfterAll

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
    FileUtils.cp_r(File.join(template, "."), root)
    FileUtils.mkdir_p(stubs)
    File.write(File.join(root, "gh-head"), head)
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

  # The script's clone `work`, and PR 55 on a scratch origin: it forked from `fork_point`, and master has
  # moved on since. Everything past the seed is committed in a second clone, `author`, so `work` has neither
  # the commits nor a current origin/master until the script fetches. The remotes are relative paths, so a
  # copy of the whole directory stays self-contained.
  def build_repositories(dir)
    work, author = %w[work author].map { |name| File.join(dir, name) }
    FileUtils.mkdir_p(work)
    git(work, "init", "--quiet", "-b", "master")
    identify(work)
    File.write(File.join(work, "f"), "x")
    git(work, "add", "f")
    git(work, "commit", "--quiet", "-m", "Seed")
    git(dir, "clone", "--quiet", "--bare", "work", "origin.git")
    git(work, "remote", "add", "origin", "../origin.git")
    git(work, "fetch", "--quiet", "origin")
    git(dir, "clone", "--quiet", "origin.git", "author")
    git(author, "remote", "set-url", "origin", "../origin.git")
    identify(author)
    @fork_point = commit(author, "Before the fork")
    @master_tip = commit(author, "After the fork")
    git(author, "push", "--quiet", "origin", "HEAD:refs/heads/master")
    git(author, "checkout", "--quiet", "--detach", fork_point)
    @head = commit(author, "Change")
    git(author, "push", "--quiet", "origin", "HEAD:refs/pull/55/head")
  end

  def identify(dir)
    git(dir, "config", "user.name", "Muse Lane Spec")
    git(dir, "config", "user.email", "muse-lane@example.invalid")
  end

  def commit(dir, subject)
    git(dir, "commit", "--quiet", "--allow-empty", "-m", subject)
    git(dir, "rev-parse", "HEAD")
  end

  def push_pr_head(subject, force: false)
    @head = commit(author, subject)
    git(author, "push", "--quiet", *("--force" if force), "origin", "HEAD:refs/pull/55/head")
    File.write(File.join(root, "gh-head"), head)
  end

  def stand_in_gh
    stand_in("gh", <<~SH)
      # A stand-in `gh pr view <n> --json <field>`: the head, the base, the closing issues and the files
      # (the files come from `.gh-files`, one path per line, when present).
      printf '%s\\n' "$*" >> #{File.join(root, 'gh.log')}
      case "$*" in
        *headRefOid*) cat #{File.join(root, 'gh-head')} ;;
        *baseRefOid*) echo #{master_tip} ;;
        *baseRefName*) cat #{File.join(root, 'gh-base')} 2>/dev/null || echo master ;;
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
            "CLAUDE_PID" => "4242", "CLAUDE_CODE_HOST_SESSION_ID" => "coordinator-host",
            "RIGOR_MUSE_STRONG_MODEL" => nil, "RIGOR_MUSE_STANDARD_MODEL" => nil }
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
    expect(out).to include("worktree   : ", "/wt/review-55", "PR 55 at head #{head} (base #{fork_point})",
                           "muse --model muse-wonder-1.0", "the issues it closes: 12 13",
                           "Load the rigor-reviewer skill first", "make no commits, pushes or comments",
                           "except a temporary one in this worktree",
                           "Severe N | Moderate N | Minor N | Nit N", "Edge: an empty tuple.")
    expect(out).not_to include("origin/master:.claude/skills/rigor-reviewer/SKILL.md` and do not load")
  end

  it "gives the reviewer the commit the PR forked from, not the newer tip of its base branch" do
    out, err, status = run_script("--review", "55", "--dry-run")

    expect(status.exitstatus).to eq(0), err
    expect(out).to include("the base commit is #{fork_point};")
    expect(out).not_to include(master_tip)
  end

  it "takes the fork point from the PR's own base branch when that is not master" do
    parent = head
    git(author, "push", "--quiet", "origin", "HEAD:refs/heads/stack/parent")
    File.write(File.join(root, "gh-base"), "stack/parent\n")
    push_pr_head("Stacked change")
    out, err, status = run_script("--review", "55", "--dry-run")

    expect(status.exitstatus).to eq(0), err
    expect(out).to include("the base commit is #{parent};")
  end

  it "stops, without a plan, when it cannot fetch the base branch or the PR has no fork point" do
    File.write(File.join(root, "gh-base"), "gone\n")
    out, err, status = run_script("--review", "55", "--dry-run")

    expect([status.exitstatus, out, err]).to match([2, "", include("cannot read the base branch gone")])

    FileUtils.rm(File.join(root, "gh-base"))
    git(author, "checkout", "--quiet", "--orphan", "unrelated")
    push_pr_head("Unrelated history", force: true)
    out, err, status = run_script("--review", "55", "--dry-run")

    expect([status.exitstatus, out, err]).to match([2, "", include("cannot compute the merge base")])
  end

  it "writes no ref, which every worktree of the clone shares and a second launch could hold locked" do
    refs = git(work, "for-each-ref")
    _out, err, status = run_script("--review", "55", "--dry-run")

    expect(status.exitstatus).to eq(0), err
    expect(git(work, "for-each-ref")).to eq(refs)
  end

  it "stops when the PR's head is missing on origin or its base branch reads empty" do
    git(author, "push", "--quiet", "origin", ":refs/pull/55/head")
    _out, err, status = run_script("--review", "55", "--dry-run")

    expect([status.exitstatus, err]).to match([2, include("cannot fetch the base branch master and the head")])

    File.write(File.join(root, "gh-base"), "")
    _out, err, status = run_script("--review", "55", "--dry-run")

    expect([status.exitstatus, err]).to match([2, include("cannot read the head and base branch of PR 55")])
  end

  it "stops when the base branch already contains the PR's head" do
    git(author, "push", "--quiet", "--force", "origin", "HEAD:refs/heads/master")
    _out, err, status = run_script("--review", "55")

    expect([status.exitstatus, err]).to match([2, include("there is no diff to review")])
    expect(File.exist?(File.join(root, "wt", "review-55"))).to be(false)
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
    before do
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

      push_pr_head("Next")
      _out, err, status = run_script("--review", "55")

      expect(status.exitstatus).to eq(2)
      expect(err).to include("another head")
    end
  end

  def review_plan(files, *)
    File.write(File.join(root, "gh-files"), files.map { |f| "#{f}\n" }.join)
    run_script("--review", "55", "--dry-run", *)
  end

  it "reviews a PR of documentation and editor support on the standard model" do
    out, err, status = review_plan(%w[docs/manual/a.md docs/handbook/b.md editors/x/README.md changelog.d/1.md
                                      README.md])

    expect(status.exitstatus).to eq(0), err
    expect(out).to include("tier       : standard (every changed path", "muse --model muse-spark-1.3")
  end

  it "reviews on the strong model as soon as one path is outside that list" do
    %w[lib/rigor/inference/x.rb bin/x .github/workflows/x.yml docs/agents/x.md docs/adr/1-x.md
       editors/x/SKILL.md editors/vscode/package.json editors/vscode/src/releaseLock.ts docs/manual/AGENTS.md
       AGENTS.md editors/vscode/.claude/commands/land.md docs/manual/.claude/settings.json
       spec/a_spec.rb].each do |path|
      out, _err, status = review_plan(["docs/manual/a.md", path])

      expect(status.exitstatus).to eq(0)
      expect(out).to include("tier       : strong (changes #{path})", "muse --model muse-wonder-1.0")
    end
  end

  it "asks for a renamed file's old name too" do
    review_plan(%w[docs/manual/a.md])

    expect(File.read(File.join(root, "gh.log"))).to include(".previous_filename")
  end

  it "takes the coordinator's --tier over the paths, and says so when it lowers it" do
    out, err, status = review_plan(%w[lib/x.rb], "--tier", "standard")

    expect(status.exitstatus).to eq(0)
    expect(out).to include("tier       : standard (from --tier)", "muse --model muse-spark-1.3")
    expect(err).to include("note: --tier standard on a PR that changes lib/x.rb")

    out, _err, _status = review_plan(%w[README.md], "--tier", "strong")

    expect(out).to include("muse --model muse-wonder-1.0")
  end

  it "refuses to lower a PR that edits the reviewer contract, by --tier or by --model" do
    [["--tier", "standard"], ["--model", "muse-spark-1.3"]].each do |args|
      _out, err, status = review_plan(%w[.claude/skills/rigor-reviewer/SKILL.md], *args)

      expect([status.exitstatus, err]).to match([2, include("edits the reviewer contract")])
    end
  end

  it "says when --model, not the tier, chose the model" do
    out, _err, _status = review_plan(%w[lib/x.rb], "--model", "own-x")

    expect(out).to include("tier       : strong (changes lib/x.rb); model set by --model")
  end

  it "takes each tier's model from its variable, and --model over both" do
    File.write(File.join(root, "gh-files"), "README.md\n")
    env = { "PATH" => "#{stubs}:#{ENV.fetch('PATH')}", "RIGOR_WT_ROOT" => File.join(root, "wt"),
            "RIGOR_MUSE_STANDARD_MODEL" => "std-x", "RIGOR_MUSE_STRONG_MODEL" => "strong-x" }
    plans = [[], ["--tier", "strong"], ["--model", "own-x"]].map do |args|
      Bundler.with_unbundled_env do
        Open3.capture3(env, script, "--review", "55", "--dry-run", *args, chdir: work, stdin_data: "")
      end.first
    end

    expect(plans.map { |plan| plan[/muse --model (\S+)/, 1] }).to eq(%w[std-x strong-x own-x])
  end

  it "consults the strong model in this checkout with writes and the shell disabled" do
    File.write(brief, "Is the cache sound?\n")
    out, err, status = run_script("--consult", brief, "--", "--sandbox-network", "restricted")

    expect(status.exitstatus).to eq(0), err
    line = File.readlines(rex_log).grep(/\Awindow new/).first
    expect(line).to include("window new consult -c #{File.realpath(work)} ", "muse --model muse-wonder-1.0",
                            "--sandbox-network restricted --disable-write --disable-shell You are consulted")
    expect(File.read(rex_log)).to include("Is the cache sound?")
    expect(line).not_to include("--env")
    expect(out).not_to include("session ", "release :")
    expect(File.exist?(claim_log)).to be(false)
    expect(File.exist?(File.join(root, "wt"))).to be(false)
  end

  it "refuses a consult or a tier it cannot run, and says why" do
    empty = File.join(root, "empty.md")
    File.write(empty, "")
    { ["--consult", File.join(root, "missing.md")] => "question file not readable",
      ["--consult", empty] => "question file is empty",
      ["--consult", brief, "--issue", "7"] => "--consult takes no claim",
      ["--consult", brief, "--review", "55"] => "not both",
      ["--tier", "strong", "feature", brief] => "--tier applies to --review only",
      ["--review", "55", "--tier", "weak"] => "unknown tier: weak" }.each do |args, message|
      _out, err, status = run_script("--dry-run", *args)
      expect([status.exitstatus, err]).to match([2, include(message)]), "for #{args.inspect}: #{err}"
    end
    _out, _err, status = run_script("--dry-run", "--consult", brief, "extra")
    expect(status.exitstatus).to eq(2)
  end

  it "shows the consult's whole argv under --dry-run" do
    out, _err, _status = run_script("--dry-run", "--consult", brief, "--", "--sandbox-network", "restricted")

    expect(out).to include("launch     : muse --model muse-wonder-1.0 --sandbox-network restricted " \
                           "--disable-write --disable-shell (+ prompt")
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
