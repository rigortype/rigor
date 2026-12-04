# frozen_string_literal: true

# Verify that every relative markdown link across the shipping docs/ tree resolves to an existing file.
#
# Covers the whole `docs/` tree EXCEPT two deliberately-excluded classes (see LINK_INTEGRITY_EXCLUDE):
#   - `docs/notes/` — transient review/session memos, not shipping docs; they carry links to external
#     papers and root-relative paths that are not maintained.
#   - `docs/CHANGELOG-0.*.x.md` — frozen historical changelog archives split out of the root CHANGELOG.md;
#     their links are relative to the repo root as authored, and several targets have since been
#     renamed/removed. Rewriting a frozen historical record is out of scope.
#
# External links (http/https) and pure in-page anchors (#section) are not checked — only relative file
# references. A trailing `:line` / `:line:col` position suffix (a `file.rb:42` source pointer) is stripped
# before the existence check.
#
# One class of external link IS gated: a SELF-referential GitHub URL, `github.com/rigortype/rigor/<blob|tree|
# raw>/<ref>/…`. Its `<ref>` is a git ref in this repository, so it can be checked against an in-repo
# authority without a network call — and it is the class that broke in #438, where four surfaces (the emitted
# `documentation_url`, the `.rigor.yml` init template, and the VS Code extension's manifest + README) named a
# `main` branch this repository has never had. Every one of them 404ed for as long as it shipped.

require "spec_helper"
require "rigor/version"
require "fileutils"
require "tmpdir"

LINK_INTEGRITY_DOCS_ROOT = File.expand_path("../../docs", __dir__)
LINK_INTEGRITY_REPO_ROOT = File.expand_path("../..", __dir__)

# Five trees of agent instructions (`.claude/skills/` contributor workflows, `skills/` user-facing ones,
# the Pi harness under `agents/pi-harness/`, its agent definitions under `.pi/`, and the takt facets under
# `.takt/`) link into this
# repository the way any document here does, and nothing resolved those links before: `waza check`, the only
# tool that reads them, stops at "link escapes skill directory" and never looks at an ESCAPING link's
# target, so a renamed ADR leaves output byte-identical to the healthy case (`docs/agents/skill-authoring.md`
# § "The `waza` review" says so, which is why the escape itself is not a defect there; a link that stays
# inside the skill directory it does resolve, and reports as "target does not exist").
#
# A placeholder link an instruction teaches the author to WRITE (`rigor-adr-author`'s `[Title](N-slug.md)`
# row) resolves to nothing, so it belongs in a code span or a fenced block, which the extractor strips.
# There is no per-link exemption here.
LINK_INTEGRITY_SKILL_ROOT_RELS = %w[.claude/skills skills agents/pi-harness .pi .takt].freeze

# A floor per tree, not one for the pair: a floor on the total cannot see one tree drop out when the other
# is large enough to carry it. Each is sized just under the current counts — `.claude/skills/` 13 files /
# 97 links, `skills/` 21 / 88, `agents/pi-harness/` 11 / 27, `.pi/` 4 / 4, `.takt/` 3 / 3 — tight enough
# that the greedy fenced-code stripper the `docs/` corpus names above goes red on the first three (78, 56
# and 21 links).
#
# The last three trees joined after the corpus was built, and `agents/pi-harness/` had been carrying a dead
# link the whole time (`rigor-lane`'s note pointer was one `..` short), which is the argument for a tree
# joining the day it starts linking into the repository. `.pi/` and `.takt/` are small because an agent
# definition and a facet are prose for a model, not documents, and all but one of the links they hold is a
# pointer at the shared reviewer contract (the exception is `.takt/README.md` → `parallel-lanes.md`) — so
# their floors sit AT the current count, not under it: losing one of those pointers is the thing worth
# failing for, and adding one never fails a floor. The cost is that retiring a reviewer band or a facet
# lowers the count, and the floor moves with it in one line, as the three above do.
#
# They move with the set in BOTH directions. ADR-81 is a skill-set optimization ADR, so retiring a skill
# legitimately lowers a count — the largest single skill carries 5 linked files and 42 links — and the
# floor is then lowered with it. A failure here is one of those two things, never a reason to widen the
# slack so that neither is visible.
LINK_INTEGRITY_SKILL_FLOORS = {
  ".claude/skills" => { files: 11, links: 90 },
  "skills" => { files: 18, links: 80 },
  "agents/pi-harness" => { files: 9, links: 24 },
  ".pi" => { files: 4, links: 4 },
  ".takt" => { files: 3, links: 3 }
}.freeze

# The `references/` git submodules hold vendored upstream sources. Contributors check them out, but CI
# does not (the test job runs without submodules), so a link into `references/` is legitimately present
# locally yet absent in CI — never gate it here. Some ADR and design-note links also point at trees that
# were removed from `references/` (PHPStan, TypeProf, Tapioca, …) and now live in the separate
# `rigor-references` repository; they are historical citations and cannot resolve in any checkout.
LINK_INTEGRITY_REFERENCES_ROOT = File.expand_path("../../references", __dir__)

# Paths (relative to docs/) whose links are intentionally not gated — see the header comment.
LINK_INTEGRITY_EXCLUDE = %r{\A(notes/|CHANGELOG-0\.\d+\.x\.md\z)}

# The repository's default branch, read from the CI workflow's push trigger. That is the authority available
# offline: CI gates pushes to the default branch by name, so a rename that skipped this file would leave the
# project with no CI at all — the one place the branch name cannot go stale unnoticed.
LINK_INTEGRITY_DEFAULT_BRANCH = File.read(
  File.join(LINK_INTEGRITY_REPO_ROOT, ".github", "workflows", "ci.yml"), encoding: "utf-8"
)[/^\s*branches:\s*\[\s*([\w.-]+)\s*\]/, 1]

# A self-referential GitHub URL and the git ref it names.
LINK_INTEGRITY_SELF_REF_URL = %r{https://github\.com/rigortype/rigor/(?:blob|tree|raw)/([\w.-]+)/}

# The surfaces gated for self-referential refs: everything a user or an editor can be handed. `docs/notes/` and
# the frozen changelog archives are excluded for the same reasons as above — a note records what a URL said at
# the time, and rewriting a frozen record to satisfy a gate would falsify it.
LINK_INTEGRITY_SELF_REF_FILES = Dir.chdir(LINK_INTEGRITY_REPO_ROOT) do
  Dir.glob(
    %w[
      README.md CONTRIBUTING.md rigortype.gemspec
      lib/**/*.rb exe/* schemas/*.json
      editors/*/*.md editors/*/package.json editors/*/src/**/*.ts
      skills/**/*.md docs/**/*.md plugins/**/*.md examples/**/*.md
      .github/workflows/*.yml
    ]
  ).grep_v(%r{\Adocs/(notes/|CHANGELOG-0\.\d+\.x\.md\z)}).sort
end.freeze

# The releases the changelogs record, and the last one cut before `docs/UPGRADE.md` existed.
LINK_INTEGRITY_RELEASES = Dir.glob(File.expand_path("../../{CHANGELOG.md,docs/CHANGELOG-*.md}", __dir__))
                             .flat_map { |path| File.read(path, encoding: "utf-8").scan(/^## \[(\d+\.\d+\.\d+)\]/) }
                             .flatten.freeze
LINK_INTEGRITY_LAST_RELEASE_WITHOUT_UPGRADE = "0.4.9"

module LinkIntegrityHelpers
  # `TrackedFiles` returns byte-exact names (its own header says why), so a tracked path whose name
  # carries high bytes stays ASCII-8BIT all the way through `File.join`. Reading it is fine — the OS
  # takes the bytes — but interpolating it into one of this file's messages is not: both the example
  # description and the broken-link line hold a non-ASCII character of their own (`—`, `→`), and
  # BINARY meeting UTF-8 raises `Encoding::CompatibilityError`. In the example description that is a
  # load-time raise, which loses every example in this file, the `docs/` corpus included — the same
  # loss the working-tree skip below was added to prevent, through another door. So: bytes for the
  # filesystem, this for anything a person reads, and a name that is not valid UTF-8 is still
  # checked, with its bad bytes shown as U+FFFD rather than taking the file down.
  def self.display(path)
    path.dup.force_encoding(Encoding::UTF_8).scrub
  end

  def extract_relative_links(content, base_dir)
    # Strip fenced code blocks and inline code spans to avoid matching code like `[T any](x T)` as a markdown link.
    stripped = content
               .gsub(/```.*?```/m, "")
               .gsub(/`[^`\n]+`/, "")
    stripped.scan(/\[(?:[^\]]*)\]\(([^)]+)\)/).flatten.filter_map do |href|
      next if href.start_with?("http://", "https://", "#", "mailto:")

      # Drop a `#anchor` fragment and any trailing `:line` / `:line:col` source-pointer suffix.
      path = href.split("#").first&.sub(/:\d+(?::\d+)?\z/, "")
      next if path.nil? || path.empty?

      resolved = File.expand_path(path, base_dir)
      # Links into the `references/` submodules are not gated (see LINK_INTEGRITY_REFERENCES_ROOT).
      next if resolved.start_with?("#{LINK_INTEGRITY_REFERENCES_ROOT}/")

      resolved
    end
  end
end

# The docs that actually generate a link-checking example below: not excluded, and carrying at least one
# relative link to check. Hoisted to a constant so the guard on its size can read it from inside an example.
LINK_INTEGRITY_LINKED_DOCS = begin
  helper = Object.new.extend(LinkIntegrityHelpers)
  Dir[File.join(LINK_INTEGRITY_DOCS_ROOT, "**", "*.md")].select do |md_path|
    next false if md_path.delete_prefix("#{LINK_INTEGRITY_DOCS_ROOT}/").match?(LINK_INTEGRITY_EXCLUDE)

    helper.extract_relative_links(File.read(md_path, encoding: "utf-8"), File.dirname(md_path)).any?
  end
end.freeze

# The same, for the skill trees. Separate from LINK_INTEGRITY_LINKED_DOCS because the floors below
# describe a much smaller corpus, and because a skill is reached by its own tree, not by `docs/`.
#
# Tracked files, not a glob of the working tree: two of these roots keep installed artifacts beside the
# instructions, and `spec/support/tracked_files.rb` records what a glob read there and why `git ls-files` is
# also the honest definition of the corpus (these trees are instructions this repository ships, not what
# sits in the directory).
#
# A path in the index that is not in the working tree — a half-finished `rm`, an interrupted rebase, a
# contributor who moved `.pi/` aside — is skipped rather than read: `File.read` would raise at load time and
# take all 300-odd examples of this file with it, including the `docs/` corpus, which has nothing to do with
# that state. The per-tree floors below report the loss instead, in their own words.
LINK_INTEGRITY_SKILL_CORPUS = lambda do |root, rels|
  helper = Object.new.extend(LinkIntegrityHelpers)
  TrackedFiles.call(root, *rels).grep(/\.md\z/).sort
              .map { |rel| File.join(root, rel) }
              .select do |md_path|
    next false unless File.file?(md_path)

    helper.extract_relative_links(File.read(md_path, encoding: "utf-8"), File.dirname(md_path)).any?
  end
end

LINK_INTEGRITY_LINKED_SKILL_DOCS = LINK_INTEGRITY_SKILL_CORPUS
                                   .call(LINK_INTEGRITY_REPO_ROOT, LINK_INTEGRITY_SKILL_ROOT_RELS).freeze

RSpec.describe "documentation link integrity" do
  extend LinkIntegrityHelpers
  include LinkIntegrityHelpers

  LINK_INTEGRITY_LINKED_DOCS.each do |md_path|
    rel = md_path.delete_prefix("#{LINK_INTEGRITY_DOCS_ROOT}/")

    it "#{rel} — all relative links exist" do
      broken = extract_relative_links(
        File.read(md_path, encoding: "utf-8"),
        File.dirname(md_path)
      ).reject { |t| File.exist?(t) }
      expect(broken).to be_empty,
                        "Broken links in #{md_path.delete_prefix("#{LINK_INTEGRITY_DOCS_ROOT}/")}:\n" +
                        broken.map { |t| "  → #{t.delete_prefix("#{LINK_INTEGRITY_DOCS_ROOT}/")} " }.join("\n")
    end
  end

  # The per-file examples above are generated at load time, so a scan that matches nothing produces NO
  # example and this file reports green having checked nothing — moving `docs/` aside takes it from 251
  # examples to 3, with no failure and no count anyone asserts. The self-referential scan below already
  # carries this guard for its own corpus, and `packaged_link_integrity_spec.rb` carries it for both of
  # its own; this is the same pin for the larger corpus here.
  #
  # A floor rather than an exact count, because this corpus DOES grow: every new document with a relative
  # link adds one. Set close to the current 248 on purpose. 230 was still too loose: `docs/design/` (17)
  # and `docs/type-specification/` (18, the BINDING spec) each fit inside the slack, so either could be
  # excluded and land exactly on the boundary, green.
  it "generates a link-checking example for a plausible number of docs, so the above is not vacuous" do
    expect(LINK_INTEGRITY_LINKED_DOCS.size).to be >= 240
  end

  # Counting documents is not enough: the link extractor is a single point of failure that the document
  # count cannot see through. Relaxing the fenced-code stripper to `/```.*```/m` — a plausible
  # simplification — takes the links actually checked from 2899 to 2439 while only 7 documents drop out,
  # so 16% of the corpus silently stops being verified and every floor above still passes.
  #
  # The slack is sized for a structural loss, not a nibble: every extractor change that drops a whole
  # SHAPE of link goes red (tables −408, list items −614, `..` paths −1336, the greedy stripper −449),
  # while a 2% trim does not. It is deliberately not tighter, because `docs/adr/README.md` alone carries
  # 116 links and rewriting that index is a legitimate edit that should not have to touch this number.
  it "extracts a plausible number of links, so a weakened extractor cannot quietly shrink the corpus" do
    helper = Object.new.extend(LinkIntegrityHelpers)
    total = LINK_INTEGRITY_LINKED_DOCS.sum do |md_path|
      helper.extract_relative_links(File.read(md_path, encoding: "utf-8"), File.dirname(md_path)).size
    end

    expect(total).to be >= 2700
  end

  # The glob cannot silently miss a new document, but the EXCLUDE can silently drop a whole subtree, and
  # it is the one line an author edits to make a noisy directory go away: adding `manual/` to it takes the
  # scan from 248 documents to 200 with no failure. So state what the exclusion is allowed to cover rather
  # than only how much survives it. `docs/notes/` records what a URL said at the time and the frozen
  # changelog archives are a historical record — rewriting either to satisfy a gate would falsify it.
  it "excludes nothing beyond docs/notes/ and the frozen changelog archives" do
    excluded = Dir[File.join(LINK_INTEGRITY_DOCS_ROOT, "**", "*.md")]
               .map { |path| path.delete_prefix("#{LINK_INTEGRITY_DOCS_ROOT}/") }
               .grep(LINK_INTEGRITY_EXCLUDE)
    unexpected = excluded.reject { |rel| rel.start_with?("notes/") || rel.match?(/\ACHANGELOG-0\.\d+\.x\.md\z/) }

    expect(unexpected).to be_empty,
                          "LINK_INTEGRITY_EXCLUDE has grown past the two surfaces it documents, so " \
                          "these documents' links are no longer checked by anything:\n" +
                          unexpected.map { |rel| "  → #{rel}" }.join("\n")
  end

  describe "the skill trees" do
    LINK_INTEGRITY_LINKED_SKILL_DOCS.each do |md_path|
      rel = LinkIntegrityHelpers.display(md_path.delete_prefix("#{LINK_INTEGRITY_REPO_ROOT}/"))

      it "#{rel} — all relative links exist" do
        shown = LinkIntegrityHelpers.display(md_path.delete_prefix("#{LINK_INTEGRITY_REPO_ROOT}/"))
        broken = extract_relative_links(
          File.read(md_path, encoding: "utf-8"),
          File.dirname(md_path)
        ).reject { |t| File.exist?(t) }
        detail = broken.map do |t|
          "  → #{LinkIntegrityHelpers.display(t.delete_prefix("#{LINK_INTEGRITY_REPO_ROOT}/"))}"
        end
        expect(broken).to be_empty, "Broken links in #{shown}:\n#{detail.join("\n")}"
      end
    end

    # Same vacuity guard as the `docs/` corpus above, and the same reason: these examples are generated at
    # load time, so a tree that moves or a glob that stops matching reports green having checked nothing.
    # One example per tree, because a tree that drops out takes its own counts to zero whatever the other
    # one holds. A failure here reads either way: the corpus went vacuous, or the skill set shrank on
    # purpose and LINK_INTEGRITY_SKILL_FLOORS is the line to move.
    LINK_INTEGRITY_SKILL_FLOORS.each do |rel, floor|
      it "generates examples for a plausible number of #{rel} documents and links" do
        docs = LINK_INTEGRITY_LINKED_SKILL_DOCS.select do |md_path|
          md_path.start_with?("#{File.join(LINK_INTEGRITY_REPO_ROOT, rel)}/")
        end
        links = docs.sum do |md_path|
          extract_relative_links(File.read(md_path, encoding: "utf-8"), File.dirname(md_path)).size
        end

        expect(docs.size).to be >= floor[:files]
        expect(links).to be >= floor[:links]
      end
    end

    # The floors above are per tree, so they only hold while the table names every tree in the corpus:
    # dropping a root from LINK_INTEGRITY_SKILL_ROOT_RELS would otherwise retire its floor with it.
    it "sets a floor for every tree in the corpus" do
      expect(LINK_INTEGRITY_SKILL_FLOORS.keys).to match_array(LINK_INTEGRITY_SKILL_ROOT_RELS)
    end

    # `git ls-files` is what keeps an installed artifact out of the corpus. Reading the working tree
    # instead was the defect, and it is this gate's own failure mode: red on a clone with
    # `.pi/npm/node_modules/`, green in CI.
    #
    # So the pin builds the condition rather than hoping to find it. Asserting against this clone
    # would be vacuous wherever the defect matters — CI has no ignored files to exclude, so the
    # assertion would pass on a corpus built either way — and asserting on the tracked list alone
    # would leave the corpus free to go back to a glob underneath it. This runs the corpus builder
    # itself, over a throwaway repository that has both an instruction and an installed artifact.
    it "takes only tracked files, so an installed artifact cannot enter the corpus" do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "skills/demo"))
        FileUtils.mkdir_p(File.join(dir, "skills/npm/node_modules/pkg"))
        File.write(File.join(dir, ".gitignore"), "skills/npm/\n")
        File.write(File.join(dir, "skills/demo/SKILL.md"), "# demo\n\n[ignore file](../../.gitignore)\n")
        File.write(File.join(dir, "skills/npm/node_modules/pkg/README.md"), "# pkg\n\n[src](src/index.ts)\n")
        TrackedFiles.git!(dir, "init", "--quiet")
        TrackedFiles.git!(dir, "add", "--", ".gitignore", "skills")

        expect(LINK_INTEGRITY_SKILL_CORPUS.call(dir, %w[skills]))
          .to eq([File.join(dir, "skills/demo/SKILL.md")])
      end
    end

    # The same builder, on a path the index holds and the working tree does not: skipped, so the file's
    # 300-odd examples still run and the floors are what report the loss.
    it "skips a tracked file that is not in the working tree" do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "skills/demo"))
        File.write(File.join(dir, "skills/demo/SKILL.md"), "# demo\n\n[gone](../gone.md)\n")
        File.write(File.join(dir, "skills/gone.md"), "# gone\n\n[demo](demo/SKILL.md)\n")
        TrackedFiles.git!(dir, "init", "--quiet")
        TrackedFiles.git!(dir, "add", "--", "skills")
        File.delete(File.join(dir, "skills/gone.md"))

        expect(LINK_INTEGRITY_SKILL_CORPUS.call(dir, %w[skills]))
          .to eq([File.join(dir, "skills/demo/SKILL.md")])
      end
    end
  end

  # #438: a self-referential GitHub URL names a ref in THIS repository, so it is checkable offline — and it is
  # the only external link class where a rename here (not upstream) is what breaks it.
  describe "self-referential GitHub URLs" do
    it "reads the default branch out of the CI workflow (guards the parse)" do
      expect(LINK_INTEGRITY_DEFAULT_BRANCH).to eq("master")
    end

    it "scans a non-empty file set (guards the globs against a tree reshuffle)" do
      expect(LINK_INTEGRITY_SELF_REF_FILES).to include("rigortype.gemspec", "README.md",
                                                       "lib/rigor/analysis/rule_catalog.rb")
    end

    # A tag would resolve too, and is deliberately NOT allowed: `blob/v0.4.0/…` 404s for every build made
    # between the version bump and the tag push, which is precisely the window a contributor reads these URLs
    # in. Pin to the default branch, or drop the ref entirely and use the published docs host.
    # The one exception: `docs/UPGRADE.md` keeps only the current edition and links an earlier one at its release
    # tag. That release must have the page (it came after `LINK_INTEGRITY_LAST_RELEASE_WITHOUT_UPGRADE`), be below
    # `Rigor::VERSION`, so its tag is already pushed, and have a changelog heading, so it was cut at all. Tags are
    # not consulted: a CI checkout need not have them.
    define_method(:without_earlier_upgrade_editions) do |path, content, current: Rigor::VERSION,
                                                         released: LINK_INTEGRITY_RELEASES|
      next content unless path == "docs/UPGRADE.md"

      content.gsub(%r{https://github\.com/rigortype/rigor/blob/v(\d+\.\d+\.\d+)/docs/UPGRADE\.md}) do |url|
        version = Regexp.last_match(1)
        number = Gem::Version.new(version)
        exists = number > Gem::Version.new(LINK_INTEGRITY_LAST_RELEASE_WITHOUT_UPGRADE) &&
                 number < Gem::Version.new(current) && released.include?(version)
        exists ? "" : url
      end
    end

    it "reads the released versions out of the changelogs" do
      expect(LINK_INTEGRITY_RELEASES).to include("0.3.0", LINK_INTEGRITY_LAST_RELEASE_WITHOUT_UPGRADE)
    end

    it "excuses only an earlier edition of the upgrade page that exists" do
      edition = ->(version) { "https://github.com/rigortype/rigor/blob/v#{version}/docs/UPGRADE.md" }
      releases = %w[0.4.8 0.4.9 0.5.0 9.9.9]
      rejected = %w[0.4.8 0.4.9 0.5.1 9.9.9].map { |version| edition.call(version) }
      rejected << "https://github.com/rigortype/rigor/blob/v0.5.0/README.md"
      content = [edition.call("0.5.0"), *rejected].join(" ")

      expect(without_earlier_upgrade_editions("docs/UPGRADE.md", content, current: "9.9.9", released: releases))
        .to eq([nil, *rejected].join(" "))
      expect(without_earlier_upgrade_editions("README.md", content, current: "9.9.9", released: releases))
        .to eq(content)
    end

    it "all name the repository's default branch" do
      offenders = LINK_INTEGRITY_SELF_REF_FILES.filter_map do |path|
        content = File.read(File.join(LINK_INTEGRITY_REPO_ROOT, path), encoding: "utf-8")
        refs = without_earlier_upgrade_editions(path, content).scan(LINK_INTEGRITY_SELF_REF_URL).flatten.uniq
                                                              .reject { |ref| ref == LINK_INTEGRITY_DEFAULT_BRANCH }
        "  → #{path}: #{refs.join(', ')}" unless refs.empty?
      end
      expect(offenders).to be_empty,
                           "Self-referential GitHub URLs naming a ref other than " \
                           "`#{LINK_INTEGRITY_DEFAULT_BRANCH}` (these 404):\n#{offenders.join("\n")}"
    end
  end
end
