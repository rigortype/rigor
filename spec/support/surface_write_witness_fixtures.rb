# frozen_string_literal: true

# The fixtures of `spec/integration/surface_write_witness_spec.rb` (ADR-137): one program per file under
# `spec/integration/fixtures/surface_write_witness/`, each a correct Ruby program that writes a method table or an
# ancestor list, or a control that does not. Ruby runs the file as written.
#
# A fixture states its tags in a comment header, one `# key: value` line each:
#
# - `cell` — the census cells of its write sites (`tool/surface_write_census.rb`: target/payload/kind), joined
#   by `; `, or `none` where the census files no site.
# - `assumption` — the named assumption of ADR-137 WD5 the program breaks (`NR`, `NV`, `NE`, `NX`, `NT`, `D`),
#   or `none`.
# - `ruby` — what the program prints.
# - `ruby -w` — `method redefined (names)` where Ruby's `-w` reports a redefinition, else `none`.
# - `today` — the diagnostics `rigor check` reports on it today, as `rule@line` with `:falsey` or `:truthy` on a
#   folded condition, joined by `; `, or `none`.
# - `prelude` — Ruby the child loads first and Rigor never sees (a gem's code), where the program needs one.
# - `note` — free text.
#
# The directories: `channels/` holds one program per issue of the channel family, `attributed/` writes the
# indexer can attribute and the model's edges, `position/` writes that land ahead of an inherited definition,
# `probes/` the consult's probes of single rules (`q…`) and the witnesses added since (`x…`). The first three
# are the consult's 85 programs.
module SurfaceWriteWitnessFixtures
  ROOT = File.expand_path("../integration/fixtures/surface_write_witness", __dir__)
  CONSULT_GROUPS = %w[channels attributed position].freeze
  ASSUMPTIONS = %w[NR NV NE NX NT D].freeze
  REQUIRED_TAGS = ["cell", "assumption", "ruby", "ruby -w", "today"].freeze

  Fixture = Data.define(:group, :name, :source, :tags) do
    def id = "#{group}/#{name}"
    def cells = list("cell")
    def today = list("today")
    def assumption = tags.fetch("assumption")
    def prelude = tags["prelude"]

    # Every program here runs cleanly and takes the branch that prints its `ruby` tag, so the one right
    # diagnostic is "always truthy" on that branch's condition: a condition folded to falsey and an error on a
    # call or a definition are wrong answers.
    def wrong_today? = today.any? { |answer| !answer.end_with?(":truthy") }

    private

    def list(key) = tags.fetch(key) == "none" ? [] : tags.fetch(key).split("; ")
  end

  def self.all
    @all ||= Dir.glob(File.join(ROOT, "*", "*.rb")).map { |path| load(path) }.freeze
  end

  def self.consult = all.select { |fixture| CONSULT_GROUPS.include?(fixture.group) }

  def self.load(path)
    source = File.read(path)
    header = source.lines.take_while { |line| line.start_with?("#") }
    tags = header.to_h { |line| line.delete_prefix("# ").chomp.split(": ", 2) }
    Fixture.new(group: File.basename(File.dirname(path)), name: File.basename(path, ".rb"), source: source,
                tags: tags)
  end
end
