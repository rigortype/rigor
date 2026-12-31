# frozen_string_literal: true

# Gates `agents/pi-harness/scripts/pi-models.sh` through its two callers, `run-queue.sh` and `run-role.sh`: the
# model each launcher picks from `pi --list-models`, observed through `DRY_RUN=1`, which prints the `pi` argv.
#
# As in land_when_green_spec.rb, a stand-in `pi` first on PATH answers the calls. Its full listing is the file
# named by PI_STUB_LISTING; a pattern argument (`pi --list-models <pattern>`) returns the rows whose
# provider/model contains the pattern, as a search does, or "No models matching". PI_STUB_SEARCH_EXTRA, when set,
# is one more line every search prints: it models pi printing text that is not a listed model. The shipped
# scripts run unchanged; MODEL and PI_BIN are cleared from the environment so the default path is exercised.

require "spec_helper"
require "fileutils"
require "open3"
require "tmpdir"

RSpec.describe "agents/pi-harness/scripts model resolution (pi-models.sh)" do
  let(:scripts) { File.expand_path("../../agents/pi-harness/scripts", __dir__) }
  let(:root) { Dir.mktmpdir("pi-models") }
  let(:header) { "provider       model                           context  max-out  thinking  images" }

  after { FileUtils.rm_rf(root) }

  # A stand-in `pi` on PATH. Its behaviour is in the file, not the spec's text, so each example reads the same stub.
  def stub_pi
    bin = File.join(root, "bin")
    FileUtils.mkdir_p(bin)
    File.write(File.join(bin, "pi"), <<~'SH')
      #!/usr/bin/env bash
      listing="$PI_STUB_LISTING"
      if [[ "$1" == "--list-models" && -n "${2:-}" ]]; then
        ere="$(sed 's/\*/.*/g' <<<"$2")"
        rows="$(awk -v re="$ere" 'NR > 1 { id = $1 "/" $2; if (tolower(id) ~ tolower(re)) print }' "$listing")"
        if [[ -n "${PI_STUB_SEARCH_EXTRA:-}" ]]; then
          echo "$PI_STUB_SEARCH_EXTRA"
        elif [[ -z "$rows" ]]; then
          echo "No models matching \"$2\""
        else
          head -1 "$listing"
          echo "$rows"
        fi
        exit 0
      fi
      if [[ "$1" == "--list-models" ]]; then
        cat "$listing"
        exit 0
      fi
      exit 2
    SH
    FileUtils.chmod(0o755, File.join(bin, "pi"))
    bin
  end

  def listing(*rows)
    path = File.join(root, "listing-#{rows.hash.abs}.txt")
    File.write(path, "#{([header] + rows).join("\n")}\n")
    path
  end

  # Runs a launcher with DRY_RUN=1 and the stub `pi`; returns [stdout, stderr, exit status].
  def launch(script, *, listing_path:, env: {})
    bin = stub_pi
    base = { "PATH" => "#{bin}:#{ENV.fetch('PATH')}", "PI_STUB_LISTING" => listing_path, "DRY_RUN" => "1",
             "MODEL" => nil, "PI_BIN" => nil, "PI_STUB_SEARCH_EXTRA" => nil }
    out, err, status = Open3.capture3(base.merge(env), File.join(scripts, script), *, stdin_data: "")
    [out, err, status.exitstatus]
  end

  # The model the launcher would pass to pi, or nil when it printed no pi command.
  def dry_run_model(out)
    out[/^DRY_RUN: .* --model (\S+)/, 1]
  end

  # macOS's /bin/bash is 3.2, which misreads an apostrophe in a heredoc inside $(...) that newer bash accepts.
  it "keeps apostrophes out of the heredocs inside $(...), so bash 3.2 can parse the launchers" do
    %w[run-role.sh run-queue.sh].each do |script|
      bodies = File.read(File.join(scripts, script)).scan(/\$\(cat <<(\w+)\n(.*?)\n\1$/m).map(&:last)

      expect(bodies).not_to be_empty
      expect(bodies).to all(satisfy { |body| !body.include?("'") })
    end
  end

  describe "run-queue.sh release" do
    it "resolves a listed id from the two-column listing, not an older model listed before it" do
      path = listing("claude-bridge  claude-opus-4-5", "claude-bridge  claude-opus-5-6", "xai  grok-4.3")
      out, _err, status = launch("run-queue.sh", "release", listing_path: path)

      expect(status).to eq(0)
      expect(dry_run_model(out)).to eq("claude-bridge/claude-opus-5-6")
    end

    it "takes a preferred id that the listing holds, over a lower-ranked one" do
      path = listing("claude-bridge  claude-opus-5-6", "acp  muse-spark")
      out, _err, status = launch("run-queue.sh", "release", listing_path: path)

      expect(status).to eq(0)
      expect(dry_run_model(out)).to eq("acp/muse-spark")
    end

    it "never takes the text of a 'No models matching' message as the model" do
      path = listing("xai  grok-4.3", %(No models matching "claude-bridge/*opus*"))
      out, err, status = launch("run-queue.sh", "release", listing_path: path)

      expect(status).to eq(1)
      expect(out).not_to include("DRY_RUN:")
      expect(err).to include("error: no models available")
    end

    it "never takes a glob that pi prints in a search result unless the full listing holds it" do
      path = listing("apple  system")
      extra = { "PI_STUB_SEARCH_EXTRA" => "Tip: claude-bridge/*opus*" }
      out, err, status = launch("run-queue.sh", "release", listing_path: path, env: extra)

      expect(status).to eq(1)
      expect(out).not_to include("DRY_RUN:")
      expect(err).to include("error: none of the patterns matched available models")
    end

    it "exits non-zero with no pi command when no preferred model is listed, naming what it looked for" do
      path = listing("apple  system", "mistral  large-4")
      out, err, status = launch("run-queue.sh", "release", listing_path: path)

      expect(status).to eq(1)
      expect(out).not_to include("DRY_RUN:")
      expect(err).to include("queue=release preferred=acp/muse-spark")
      expect(err).to include("claude-bridge/claude-opus-5-6")
    end

    it "passes MODEL= through unchanged, even when the listing holds no preferred model" do
      path = listing("apple  system")
      out, _err, status = launch("run-queue.sh", "release", listing_path: path, env: { "MODEL" => "x" })

      expect(status).to eq(0)
      expect(dry_run_model(out)).to eq("x")
    end
  end

  describe "run-role.sh, one example per role on a fixed listing" do
    it "architect resolves the only listed preferred-band model through pi's search (xai/grok-4.3)" do
      path = listing("xai  grok-4.3", "xai  grok-4.5")
      out, _err, status = launch("run-role.sh", "architect", listing_path: path)

      expect(status).to eq(0)
      expect(dry_run_model(out)).to eq("xai/grok-4.3")
    end

    it "orchestrator falls back to the architect band when Muse is not listed (xai/grok-4.3)" do
      path = listing("xai  grok-4.3", "xai  grok-4.5")
      out, _err, status = launch("run-role.sh", "orchestrator", listing_path: path)

      expect(status).to eq(0)
      expect(dry_run_model(out)).to eq("xai/grok-4.3")
    end

    it "reviewer resolves a bare-pattern entry (xai/grok, via the search) to xai/grok-4.3" do
      path = listing("xai  grok-4.3", "xai  grok-4.5")
      out, _err, status = launch("run-role.sh", "reviewer", listing_path: path)

      expect(status).to eq(0)
      expect(dry_run_model(out)).to eq("xai/grok-4.3")
    end

    it "lane resolves a pattern entry (deepseek-v4.1-flash) to devin/deepseek-v4.1-flash" do
      path = listing("devin  deepseek-v4.1-flash")
      out, _err, status = launch("run-role.sh", "lane", listing_path: path)

      expect(status).to eq(0)
      expect(dry_run_model(out)).to eq("devin/deepseek-v4.1-flash")
    end

    it "docs resolves a gemini entry to google/gemini-3.5-flash-lite" do
      path = listing("google  gemini-3.5-flash-lite")
      out, _err, status = launch("run-role.sh", "docs", listing_path: path)

      expect(status).to eq(0)
      expect(dry_run_model(out)).to eq("google/gemini-3.5-flash-lite")
    end

    # Every role's first choice, listed last so that listing order cannot pick it. Architect shares the
    # orchestrator's listing and must not take its Muse Spark.
    {
      "architect" => ["claude-bridge/claude-opus-5-6", ["acp  muse-spark", "xai  grok-4.7"]],
      "orchestrator" => ["acp/muse-spark", ["claude-bridge  claude-opus-5-6", "xai  grok-4.7"]],
      "lane" => ["opendesign/deepseek-v4.1-flash", ["opencode-go  deepseek-v4.1-flash"]],
      "reviewer" => ["xai/grok-4.6", ["acp  muse-wonder", "claude-bridge  claude-opus-5-6", "xai  grok-4.7"]],
      "docs" => ["antigravity/gemini-4-hydrogen", ["antigravity  gemini-4-carbon", "google  gemini-3.8-flash"]]
    }.each do |role, (preferred, others)|
      it "#{role} takes #{preferred} over the lower-ranked models" do
        path = listing(*others, preferred.sub("/", "  "))
        out, _err, status = launch("run-role.sh", role, listing_path: path)

        expect(status).to eq(0)
        expect(dry_run_model(out)).to eq(preferred)
      end
    end

    it "reviewer without Grok takes Opus, so that it does not repeat the Muse co-primary pass" do
      path = listing("acp  muse-wonder", "claude-bridge  claude-opus-5-6")
      out, _err, status = launch("run-role.sh", "reviewer", listing_path: path)

      expect(status).to eq(0)
      expect(dry_run_model(out)).to eq("claude-bridge/claude-opus-5-6")
    end

    it "reviewer takes Muse Wonder when neither Grok nor Opus is listed" do
      path = listing("claude-bridge  claude-fable-5-2", "acp  muse-wonder")
      out, _err, status = launch("run-role.sh", "reviewer", listing_path: path)

      expect(status).to eq(0)
      expect(dry_run_model(out)).to eq("acp/muse-wonder")
    end

    it "exits non-zero, with no pi command, when only an unpreferred provider is listed, and names the role" do
      path = listing("mistral  large-4")
      out, err, status = launch("run-role.sh", "reviewer", listing_path: path)

      expect(status).to eq(1)
      expect(out).not_to include("DRY_RUN:")
      expect(err).to include("role=reviewer preferred=xai/grok-4.6")
    end
  end
end
