#!/usr/bin/env ruby
# frozen_string_literal: true

# Scaffolds the mechanical 70 % of a built-in catalog import:
# - the `TOPICS` entry in `tool/extract_builtin_catalog.rb`
# - the matching `BASE_CLASS_VARS` row when a new `rb_c*` /
#   `rb_m*` global needs to be registered
# - the loader file under `lib/rigor/inference/builtins/`
# - the `CATALOG_BY_CLASS` row (`MODULE_CATALOGS` with `--module`) plus
#   the `require_relative` line in
#   `lib/rigor/inference/method_dispatcher/constant_folding.rb`
# - a fixture stub under `spec/integration/fixtures/`
# - the matching integration `describe` block in
#   `spec/integration/type_construction_spec.rb`
#
# Manual follow-ups the script intentionally leaves to the operator (the per-class judgement calls):
# - blocklist curation in the loader file (read the generated
#   YAML and add false-positive `:leaf` entries with one-line
#   comments naming the indirect mutator helper);
# - fixture body — replace the placeholder `assert_type` lines
#   with the receiver-specific projections the catalog unlocks;
# - the changelog fragment under `changelog.d/`.
#
# Every edit is computed before the first write, so a run that cannot find where to insert a row
# aborts with the tree untouched instead of reporting success.
#
# Usage:
#   ruby tool/scaffold_builtin_catalog.rb TOPIC CLASS_NAME [OPTIONS]
#
#   TOPIC          Topic key in TOPICS (lowercase, e.g. "time").
#   CLASS_NAME     Ruby class identifier (e.g. "Time").
#
# Options:
#   --c-path PATH       Source `.c` file (default: references/ruby/<topic>.c)
#   --rb-prelude PATH   Prelude `.rb` file (default: references/ruby/<topic>.rb if present, else nil)
#   --rbs PATH          RBS sig file inside the `rbs` gem (default: core/<topic>.rbs)
#   --init-fn NAME      Init function name (default: "Init_<ClassName>")
#   --rb-global SYM     `rb_c*` / `rb_m*` global to register in BASE_CLASS_VARS
#   --module            CLASS_NAME is a module (Comparable, Enumerable, …)
#                       — add a `MODULE_CATALOGS` row, matched against the
#                       receiver's ancestors, instead of `CATALOG_BY_CLASS`,
#                       and write no fixture or integration example.
#   --extract           Run the extractor for TOPIC after scaffolding
#   --dry-run           Print planned actions without writing
#   -h / --help         Show this banner

require "optparse"
require "fileutils"
require "prism"

ROOT = File.expand_path("..", __dir__)

# ---------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------

options = {
  c_path: nil,
  rb_prelude: nil,
  rbs_path: nil,
  init_fn: nil,
  rb_global: nil,
  module_kind: false,
  extract: false,
  dry_run: false
}

parser = OptionParser.new do |opts|
  opts.banner = "Usage: ruby tool/scaffold_builtin_catalog.rb TOPIC CLASS_NAME [OPTIONS]"
  opts.on("--c-path PATH") { |v| options[:c_path] = v }
  opts.on("--rb-prelude PATH") { |v| options[:rb_prelude] = v }
  opts.on("--rbs PATH") { |v| options[:rbs_path] = v }
  opts.on("--init-fn NAME") { |v| options[:init_fn] = v }
  opts.on("--rb-global SYM") { |v| options[:rb_global] = v }
  opts.on("--module") { options[:module_kind] = true }
  opts.on("--extract") { options[:extract] = true }
  opts.on("--dry-run") { options[:dry_run] = true }
  opts.on("-h", "--help") do
    puts opts
    exit 0
  end
end

parser.parse!(ARGV)

if ARGV.size != 2
  warn parser.help
  exit 1
end

topic = ARGV[0]
class_name = ARGV[1]

unless topic.match?(/\A[a-z][a-z0-9_]*\z/)
  warn "TOPIC must be a lowercase identifier (got #{topic.inspect})"
  exit 1
end

unless class_name.match?(/\A[A-Z][A-Za-z0-9_]*\z/)
  warn "CLASS_NAME must be a Capitalised identifier (got #{class_name.inspect})"
  exit 1
end

c_path = options[:c_path] || "references/ruby/#{topic}.c"
prelude = options[:rb_prelude]
prelude = "references/ruby/#{topic}.rb" if prelude.nil? && File.file?(File.join(ROOT, "references/ruby/#{topic}.rb"))
rbs_path = options[:rbs_path] || "core/#{topic}.rbs"
init_fn = options[:init_fn] || "Init_#{class_name}"
rb_global = options[:rb_global]

unless File.file?(File.join(ROOT, c_path))
  warn "C path does not exist: #{c_path}"
  exit 1
end

# ---------------------------------------------------------------------
# Targets
# ---------------------------------------------------------------------

EXTRACTOR_PATH = "tool/extract_builtin_catalog.rb"
LOADER_DIR = "lib/rigor/inference/builtins"
LOADER_PATH = "#{LOADER_DIR}/#{topic}_catalog.rb"
DISPATCHER_PATH = "lib/rigor/inference/method_dispatcher/constant_folding.rb"
FIXTURE_DIR = "spec/integration/fixtures"
FIXTURE_PATH = "#{FIXTURE_DIR}/#{topic}_catalog.rb"
INTEGRATION_SPEC_PATH = "spec/integration/type_construction_spec.rb"

CATALOG_CONST = "#{class_name.upcase}_CATALOG"

# ---------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------

def report(msg, dry_run:)
  prefix = dry_run ? "[scaffold dry-run]" : "[scaffold]"
  puts "#{prefix} #{msg}"
end

# Absolute path => content, written together once every edit has been computed.
PLANNED_WRITES = {}

def write_file!(rel, content, dry_run:)
  full = File.join(ROOT, rel)
  if File.exist?(full)
    warn "[scaffold] refusing to overwrite existing #{rel}; remove it first if you intend to re-scaffold."
    exit 1
  end
  report("write   #{rel}", dry_run: dry_run)
  PLANNED_WRITES[full] = content
end

def edit_file!(rel, dry_run:)
  full = File.join(ROOT, rel)
  body = File.read(full, encoding: "UTF-8")
  new_body = yield(body)
  if new_body == body
    report("no-op   #{rel} (already contains the scaffold; remove the existing entry first to re-scaffold)",
           dry_run: dry_run)
    return
  end

  report("update  #{rel}", dry_run: dry_run)
  PLANNED_WRITES[full] = new_body
end

def missing_anchor!(what)
  abort("[scaffold] cannot find where to add #{what}; nothing was written. Update the lookup in #{$PROGRAM_NAME}.")
end

# The Array or Hash literal assigned to constant `name`, through `.freeze` or `Ractor.make_shareable(...)`.
def table_literal(body, name)
  nodes = [Prism.parse(body).value]
  while (node = nodes.shift)
    if node.is_a?(Prism::ConstantWriteNode) && node.name == name.to_sym
      value = node.value
      value = value.arguments&.arguments&.first || value.receiver while value.is_a?(Prism::CallNode)
      return value if value.is_a?(Prism::ArrayNode) || value.is_a?(Prism::HashNode)
    end
    nodes.concat(node.compact_child_nodes)
  end
end

def table_key?(body, name, key)
  table = table_literal(body, name) || missing_anchor!("the #{name} row")
  table.elements.any? { |pair| pair.key.is_a?(Prism::StringNode) && pair.key.unescaped == key }
end

# Adds `row` on its own lines after the last element of the table `name`, keeping a trailing comma or comment on that
# element's line. Read from the syntax tree because a pattern that misses the table leaves the catalog unrouted, and
# one that runs past it edits the next table (#4468).
def append_row!(body, name, row)
  table = table_literal(body, name)
  last = table&.elements&.last
  missing_anchor!("the #{name} row") if last.nil? || last.location.end_line == table.closing_loc.start_line

  offset = last.location.end_offset
  head = body.byteslice(0, offset)
  rest_of_line, tail = body.byteslice(offset..).split("\n", 2)
  rest_of_line = ",#{rest_of_line}" unless rest_of_line.lstrip.start_with?(",")
  indented = row.gsub(/^(?=.)/, " " * last.location.start_column)
  "#{head}#{rest_of_line}\n#{indented}\n#{tail}"
end

# ---------------------------------------------------------------------
# Templates
# ---------------------------------------------------------------------

topics_block = <<~ENTRY.chomp
  "#{topic}" => {
    init_function: "#{init_fn}",
    ruby_c_path: "#{c_path}",
    ruby_prelude_path: #{prelude ? "\"#{prelude}\"" : "nil"},
    rbs_paths: {
      "#{class_name}" => "#{rbs_path}"
    },
    c_index_paths: %w[#{c_path}],
    output_path: "data/builtins/ruby_core/#{topic}.yml"
  }
ENTRY

loader_header_lines =
  if options[:module_kind]
    [
      "      # `#{class_name}` module catalog. Singleton — load once.",
      "      #",
      "      # `#{class_name}` is a Ruby module, not a class, so the",
      "      # catalog is routed through `MODULE_CATALOGS` in",
      "      # `MethodDispatcher::ConstantFolding` (ancestor-chain",
      "      # lookup), not through `CATALOG_BY_CLASS`."
    ]
  else
    [
      "      # `#{class_name}` catalog. Singleton — load once, consult during",
      "      # dispatch.",
      "      #",
      "      # TODO(blocklist curation): read",
      "      # `data/builtins/ruby_core/#{topic}.yml` and add per-method",
      "      # blocklist entries for any `:leaf` classifications that are",
      "      # actually mutators or otherwise unsafe to fold. Each entry",
      "      # SHOULD carry a one-line comment naming the indirect mutator",
      "      # helper that triggered the false positive (see",
      "      # `string_catalog.rb`, `array_catalog.rb`, `time_catalog.rb`",
      "      # for the canonical shape)."
    ]
  end

blocklist_inner_lines =
  if options[:module_kind]
    []
  else
    [
      "            # initialize_copy is blocklisted by convention so a",
      "            # hypothetical future `Constant<#{class_name}>` carrier",
      "            # cannot fold an aliasing copy through the catalog.",
      "            :initialize_copy"
    ]
  end

blocklist_block_lines =
  if blocklist_inner_lines.empty?
    ["          \"#{class_name}\" => Set[]"]
  else
    [
      "          \"#{class_name}\" => Set[",
      *blocklist_inner_lines,
      "          ]"
    ]
  end

loader_template = ([
  "# frozen_string_literal: true",
  "",
  "require_relative \"method_catalog\"",
  "",
  "module Rigor",
  "  module Inference",
  "    module Builtins"
] + loader_header_lines + [
  "      #{class_name.upcase}_CATALOG = MethodCatalog.for_topic(",
  "        \"#{topic}\",",
  "        mutating_selectors: {",
  *blocklist_block_lines,
  "        }",
  "      )",
  "    end",
  "  end",
  "end",
  ""
]).join("\n")

fixture_template = <<~RUBY
  require "rigor/testing"
  include Rigor::Testing

  # Catalog-driven folding for `#{class_name}` — generated by
  # `tool/scaffold_builtin_catalog.rb`. Replace the placeholder
  # assertions below with class-specific projections that the
  # newly imported catalog unlocks.

  # TODO(scaffold): drive at least one method dispatch through
  # the catalog (e.g. an instance reader, a singleton constructor,
  # or a blocklisted mutator) and `assert_type` against the
  # resulting type's `describe(:short)` rendering.
  #
  # Example shape (delete after replacing):
  #
  #   t = #{class_name}.new
  #   assert_type("#{class_name}", t)
  #   assert_type("Integer", t.some_reader)
  RUBY

integration_describe = <<~RUBY.gsub(/^(?=.)/, "  ")
    describe "fixtures/#{topic}_catalog.rb — #{class_name} catalog-driven folding" do
      let(:harness) { harness_for("#{topic}_catalog") }

      it "self-asserts the new #{class_name} catalog coverage" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end
    end
RUBY

# ---------------------------------------------------------------------
# Edits
# ---------------------------------------------------------------------

dry_run = options[:dry_run]

# 1. TOPICS entry + (optional) BASE_CLASS_VARS row
edit_file!(EXTRACTOR_PATH, dry_run: dry_run) do |body|
  next body if table_key?(body, "TOPICS", topic)

  if rb_global && !table_key?(body, "BASE_CLASS_VARS", rb_global)
    body = append_row!(body, "BASE_CLASS_VARS", %("#{rb_global}" => "#{class_name}"))
  end
  append_row!(body, "TOPICS", topics_block)
end

# 2. Loader file
write_file!(LOADER_PATH, loader_template, dry_run: dry_run)

# 3. require_relative + the routing row
edit_file!(DISPATCHER_PATH, dry_run: dry_run) do |body|
  next body if body.include?("Builtins::#{CATALOG_CONST}")

  # Both class and module catalogs need the require_relative line so the constant exists at boot.
  last_require = body[/.*^require_relative "\.\.\/builtins\/\w+_catalog"\n/m] || missing_anchor!("the require_relative line")
  body = "#{last_require}require_relative \"../builtins/#{topic}_catalog\"\n#{body.delete_prefix(last_require)}"

  # The leading `::` keeps a name Rigor also defines under its own namespaces from resolving there.
  entry = %(Builtins::#{CATALOG_CONST}, "#{class_name}")
  if options[:module_kind]
    append_row!(body, "MODULE_CATALOGS", "[::#{class_name}, #{entry}]")
  else
    append_row!(body, "CATALOG_BY_CLASS", "[::#{class_name}, [#{entry}]]")
  end
end

# 4. Fixture file (skipped under --module: a module has no receiver
#    of its own, so the operator asserts through a class that includes it).
unless options[:module_kind]
  write_file!(FIXTURE_PATH, fixture_template, dry_run: dry_run)
end

# 5. Integration describe block — append before the `end` of the
#    outer RSpec.describe. Skipped under --module for the same reason.
unless options[:module_kind]
  edit_file!(INTEGRATION_SPEC_PATH, dry_run: dry_run) do |body|
    next body if body.include?("fixtures/#{topic}_catalog.rb")

    missing_anchor!("the integration example") unless body.end_with?("\nend\n")
    "#{body.delete_suffix("end\n")}\n#{integration_describe}end\n"
  end
end

unless dry_run
  PLANNED_WRITES.each do |path, content|
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
  end
end

# 6. Optionally run the extractor for the new topic.
if options[:extract] && !dry_run
  Dir.chdir(ROOT) do
    # Already inside the Flake (the skill runs this script through `nix develop`), so no nested `nix`.
    cmd = ["bundle", "exec", "ruby", "tool/extract_builtin_catalog.rb", topic]
    report("run     #{cmd.join(" ")}", dry_run: false)
    system(*cmd) || abort("[scaffold] extractor run failed")
  end
end

# ---------------------------------------------------------------------
# Final checklist
# ---------------------------------------------------------------------

yaml_path = "data/builtins/ruby_core/#{topic}.yml"
inspect_step =
  if options[:extract]
    "Read #{yaml_path}"
  else
    "Run `bundle exec ruby tool/extract_builtin_catalog.rb #{topic}`, then read\n     #{yaml_path}"
  end
require_note = "If Ruby does not load #{class_name} at boot, `require` its library at the\n     top of the loader file, as date_catalog.rb does."
landing_steps = <<~STEPS.gsub(/^(?=.)/, "  ").chomp
  3. Run `make verify-changed`, commit, and push a Draft PR: CI runs
     the self-check over the whole of `lib`.
  4. Add a changelog fragment at changelog.d/added/<branch-slug>.md
     (see changelog.d/README.md); it links the PR.
STEPS

if options[:module_kind]
  puts <<~CHECKLIST

    #{dry_run ? "Dry run (module mode); nothing written. After the real run:" : "Done (module mode). Now run the manual follow-ups:"}

      1. #{inspect_step}
         and curate the blocklist in
         #{LOADER_PATH}.
      2. Add an `assert_type` fixture that reaches the module through
         a class that includes it: `MODULE_CATALOGS` answers only
         when the receiver's own catalog has no entry for the method.
         #{require_note.gsub("\n     ", "\n         ")}
    #{landing_steps}
  CHECKLIST
else
  puts <<~CHECKLIST

    #{dry_run ? "Dry run; nothing written. After the real run:" : "Done. Now run the manual follow-ups:"}

      1. #{inspect_step}
         and curate the blocklist in
         #{LOADER_PATH} (mark any
         false-positive `:leaf` classification with a one-line comment
         naming the indirect mutator helper). If #{class_name} inherits from
         a class already in `CATALOG_BY_CLASS`, move its row above that
         class: the first matching row wins.
         #{require_note.gsub("\n     ", "\n         ")}
      2. Replace the placeholder in
         #{FIXTURE_PATH} with receiver-specific
         `assert_type` projections that exercise the new catalog.
    #{landing_steps}
  CHECKLIST
end
