# frozen_string_literal: true

# ADR-141 WD6 — the gate between the two inline-RBS readers. Each fixture under
# `spec/fixtures/inline_reader_differential/` is one construct, and {ROWS} says what the built-in reader
# (`RBS::InlineParser`) must do with it compared with the `rbs-inline` gem:
#
# - `equal`: both readers declare the same facts, and there is at least one.
# - `builtin_notice`: the built-in reader declares a subset of the gem's facts — the construct is absent, never
#   different — and says so with the named notice. A row that also writes `expected` pins the built-in reader's
#   facts exactly.
# - `gem_defect`: the built-in reader declares exactly the facts the row writes out, and the gem declares others.
# - `absent`: neither reader contributes, and a control (the same file without the comment, or without the
#   magic-comment requirement) contributes on both, so the row cannot pass by reading nothing.
#
# A row's `notice` must be among the built-in reader's notices; `notices` must be all of them.
#
# A fact is `[owner, kind, member, type, visibility, annotations]`, read by `RBS::Parser` from the text each reader
# renders, so formatting and echoed comments do not count. The parameter list of a member marked
# `%a{rigor:v1:inferred-signature}` is not a fact: the engine reads such a member's arity off the `def` itself
# (`Source::ParameterEnvelope`), and the readers spell the placeholder differently (`(untyped x)` against `(?)`).
# The normalisation is `InlineReaderDiff::Facts` in `tool/inline_reader_diff.rb`, which measures whole projects the
# same way.
#
# Rows marked `raw_pin` pin a WD3 guard: the raw upstream parser's facts must differ from the guarded output, so the
# guard is live, and the pin goes red when upstream fixes the defect and the guard can go.

require "spec_helper"
require "tmpdir"

unless defined?(RBS_INLINE_PLUGIN_LIB)
  RBS_INLINE_PLUGIN_LIB = File.expand_path(
    "../../../plugins/rigor-rbs-inline/lib", __dir__
  )
end
$LOAD_PATH.unshift(RBS_INLINE_PLUGIN_LIB) unless $LOAD_PATH.include?(RBS_INLINE_PLUGIN_LIB)
require "rigor-rbs-inline"
require_relative "../../../tool/inline_reader_diff"

# The gate's instruments: the facts each reader declares, and the raw upstream parser's.
module InlineReaderDifferential
  ROOT = File.expand_path("../../..", __dir__)
  FIXTURE_DIR = "spec/fixtures/inline_reader_differential"
end

# The table: one row per fixture.
module InlineReaderDifferential
  ROWS = {
    "singleton_class.rb" => {
      class: :gem_defect, raw_pin: true, notice: /`def self\.meta` on line 10 stands inside `class << self`/,
      # The gem declares `count` on instances, `meta` and `stray` on the class, and `include` on instances.
      expected: [
        ["", "class", "Registry", "", "public", []],
        ["Registry", "def.self", "lookup", "(String) -> Integer", "public", []],
        ["Registry", "attr_reader.self", "count", "Integer", "public", []],
        ["Registry", "def", "size", "() -> Integer", "public", []]
      ]
    },
    "rebinding_blocks.rb" => {
      class: :gem_defect, raw_pin: true,
      notice: /`def concern_class_method` on line 20 stands inside a block that runs with another `self`/,
      # The gem declares every `def` in a block on instances of `Rebound`. Upstream reads only receiverless blocks, so
      # `String.class_eval`, `Class.new` and `[1].each` reach neither the raw parser nor this reader.
      expected: [
        ["", "class", "Rebound", "", "public", []],
        ["Rebound", "def", "own_class_eval", "() -> Integer", "public", []],
        ["Rebound", "class", "Rebound::Nested", "", "public", []],
        ["Rebound::Nested", "def", "lexical", "() -> Integer", "public", []],
        ["Rebound", "def", "control", "() -> Integer", "public", []]
      ]
    },
    "rebinding_in_singleton_class.rb" => {
      # Both readers drop every member; the raw parser declares `meta`, `meta_count`, `LIMIT`, `Inner` and `OTHER` on
      # `Keeper`, and passing `class << self` through would declare `meta` as `def self.meta`.
      class: :builtin_notice, raw_pin: true,
      notice: /`def meta` on line 7 stands inside a `class << <expression>` body or a block that runs with another/
    },
    "untyped_constant.rb" => { class: :builtin_notice, raw_pin: true, no_notices: true },
    "dropped_constant_refs.rb" => { class: :equal, no_notices: true },
    "inexact_data_like.rb" => {
      # The gem declares each with a `new` that takes no argument (`Data.define(*FIELDS)`, `Data.define("a")`);
      # the built-in reader declares each by name only (`rigor:v1:opaque`), and says so. (A `Struct.new` of the same
      # shapes is a `Struct[]` the gem cannot parse, so it has no row here; `rbs_inline_builtin_reader_spec.rb`
      # covers it.)
      class: :builtin_notice,
      notices: [
        /`Spread = Data\.define\(…\)` on line 5 does not name its members as literal symbols/,
        /`Named = Data\.define\(…\)` on line 6 does not name its members as literal symbols/
      ],
      expected: [
        ["", "class", "Fields", "", "public", []],
        ["Fields", "class", "Fields::Named", "", "public", ["rigor:v1:opaque"]],
        ["Fields", "class", "Fields::Spread", "", "public", ["rigor:v1:opaque"]],
        ["Fields", "def", "count", "() -> Integer", "public", []]
      ]
    },
    "unrepresentable_params.rb" => {
      class: :gem_defect, raw_pin: true,
      expected: [
        ["", "class", "Forwarder", "", "public", []],
        ["Forwarder", "def", "destructure", "(?) -> untyped", "public", ["rigor:v1:inferred-return"]],
        ["Forwarder", "def", "forward", "(?) -> String", "public", []],
        ["Forwarder", "def", "written", "(Array[Integer], Integer) -> Integer", "public", []]
      ]
    },
    "endless_trailing.rb" => { class: :builtin_notice, notice: /trailing `#: Integer` on line 3 annotates an endless/ },
    "generic_stand_down.rb" => {
      # Declared with the type parameter its tag writes (`class Box[T]`, which the facts do not spell), so
      # `Box[Integer]` in another file resolves; `rbs_inline_builtin_reader_spec.rb` pins the parameter.
      class: :builtin_notice, notice: /uses `@rbs generic` \(line 2\)/,
      expected: [["", "class", "Box", "", "public", []]]
    },
    "embedded_rbs_stand_down.rb" => { class: :builtin_notice, notice: /uses `@rbs!` \(line 3\)/ },
    "visibility.rb" => {
      # The gem leaves `private :named` and `private :pin=` public, and leaks `module_function` into the next class.
      class: :gem_defect,
      expected: [
        ["", "class", "Account", "", "public", []],
        ["Account", "def", "balance", "() -> Integer", "public", []],
        ["Account", "def", "secret", "() -> Integer", "private", []],
        ["Account", "def", "named", "() -> Integer", "private", []],
        ["Account", "attr_reader", "pin", "Integer", "public", []],
        ["Account", "attr_writer", "pin", "Integer", "private", []],
        ["Account", "def", "sectioned", "() -> Integer", "private", []],
        ["", "module", "Helpers", "", "public", []],
        ["Helpers", "def.self?", "helper", "() -> String", "public", []],
        ["", "class", "AfterHelpers", "", "public", []],
        ["AfterHelpers", "def", "plain", "() -> Integer", "public", []]
      ]
    },
    "parameter_shapes.rb" => {
      # #3796: the gem drops a required parameter after an optional or a splat one.
      class: :gem_defect,
      expected: [
        ["", "class", "Shapes", "", "public", []],
        ["Shapes", "def", "post_required", "(Integer x, ?untyped y, untyped z) -> untyped", "public",
         ["rigor:v1:inferred-return"]],
        ["Shapes", "def", "splat_then_required", "(*String rest, untyped last) -> untyped", "public",
         ["rigor:v1:inferred-return"]],
        ["Shapes", "def", "keywords", "(key: Symbol, ?opt: Integer, **String others) -> untyped", "public",
         ["rigor:v1:inferred-return"]],
        ["Shapes", "def", "block", "() { (Integer) -> void } -> void", "public", []]
      ]
    },
    "nested_names.rb" => { class: :equal },
    "provenance.rb" => { class: :equal },
    "rdoc_directives.rb" => { class: :equal, no_notices: true },
    "members.rb" => { class: :equal, no_notices: true },
    "disabled.rb" => { class: :absent, control: :strip_first_line },
    "magic_comment_required.rb" => { class: :absent, require_magic_comment: true, control: :no_requirement },
    "magic_comment_enabled.rb" => { class: :equal, require_magic_comment: true },
    "gem_only_inherits.rb" => { class: :builtin_notice, notice: /uses `@rbs inherits` \(line 2\)/ },
    "rbs_use.rb" => { class: :equal, no_notices: true },
    "rbs_use_stand_down.rb" => {
      class: :builtin_notice, notice: /uses `@rbs inherits` \(line 6\)/,
      expected: [
        ["", "use", "Ledger::Entry", "", "public", []],
        ["", "module", "Shelf", "", "public", []],
        ["Shelf", "class", "Shelf::Names", "< Array[Entry]", "public", []],
        ["Shelf", "class", "Shelf::Row", "< Data", "public", []],
        ["Shelf::Row", "attr_reader", "entry", "Entry", "public", []],
        ["Shelf::Row", "def.self", "new", "(Entry entry) -> instance | (entry: Entry) -> instance", "public", []],
        ["Shelf::Row", "def.self", "members", "() -> [ :entry ]", "public", []],
        ["Shelf::Row", "def", "members", "() -> [ :entry ]", "public", []]
      ]
    },
    "stand_down_skeleton.rb" => {
      # A stood-down file declares its classes and modules, and its `Data.define` classes, but not `total`, the class
      # alias, `Ranked`'s self-type or `LIMIT`. The generic `Box` and `Keyed` carry their tags' type parameters (which
      # the facts do not spell). `OrderError` and `Counts`, whose superclass no matching `@rbs inherits` tag names
      # (`Counts`'s tag names `Hash`, the code `Array`), and `Spread`, whose members are not literal symbols, are
      # declared by name only (`rigor:v1:opaque`), with what they nest.
      class: :builtin_notice, notice: /uses `@rbs inherits` \(line 4\)/,
      expected: [
        ["", "module", "Herbish", "", "public", []],
        ["Herbish", "class", "Herbish::Box", "", "public", []],
        ["Herbish::Box", "class", "Herbish::Box::Lid", "", "public", []],
        ["Herbish", "class", "Herbish::Counts", "", "public", ["rigor:v1:opaque"]],
        ["Herbish::Counts", "class", "Herbish::Counts::Inside", "", "public", []],
        ["Herbish", "module", "Herbish::Keyed", "", "public", []],
        ["Herbish::Keyed", "class", "Herbish::Keyed::Key", "", "public", []],
        ["Herbish", "class", "Herbish::Names", "< Array[String]", "public", []],
        ["Herbish::Names", "class", "Herbish::Names::OrderError", "", "public", ["rigor:v1:opaque"]],
        ["Herbish::Names", "class", "Herbish::Names::Spread", "", "public", ["rigor:v1:opaque"]],
        ["Herbish::Names", "class", "Herbish::Names::Plain", "", "public", []],
        ["Herbish::Names", "class", "Herbish::Names::Entry", "< Data", "public", []],
        ["Herbish::Names::Entry", "attr_reader", "value", "untyped", "public",
         ["rigor:v1:inferred-return", "rigor:v1:inferred-signature"]],
        ["Herbish::Names::Entry", "def.self", "new", "(untyped value) -> instance | (value: untyped) -> instance",
         "public", []],
        ["Herbish::Names::Entry", "def.self", "members", "() -> [ :value ]", "public", []],
        ["Herbish::Names::Entry", "def", "members", "() -> [ :value ]", "public", []],
        ["Herbish", "module", "Herbish::Ranked", "", "public", []]
      ]
    },
    "gem_only_override.rb" => { class: :builtin_notice, notice: /`@rbs override` on line 3 is grammar only/ },
    "gem_only_module_self_space.rb" => {
      class: :builtin_notice, notice: /`@rbs module-self Foo` \(without the colon\) on line 2/
    },
    "gem_only_annotation_line.rb" => { class: :builtin_notice, notice: /own-line `# @rbs %a\{…\}` on line 3/ },
    "gem_only_trailing_note.rb" => { class: :builtin_notice, notice: /`#: … -- comment` note on line 3/ },
    "gem_only_attached_ivar.rb" => { class: :builtin_notice, notice: /`# @rbs @ivar: T` in a position .* on line 3/ },
    "module_self_colon.rb" => {
      class: :gem_defect,
      expected: [
        ["", "module", "Coloned", ": BasicObject", "public", []],
        ["Coloned", "def", "count", "() -> Integer", "public", []]
      ]
    },
    "class_alias.rb" => {
      class: :gem_defect,
      expected: [
        ["", "class", "Original", "", "public", []],
        ["Original", "def", "count", "() -> Integer", "public", []],
        ["", "class-alias", "Alias", "Original", "public", []]
      ]
    },
    # ADR-112 (#3792): both readers read `@extrbs` with the same rulings.
    "extrbs_opt_in.rb" => { class: :equal, no_notices: true },
    "extrbs_same_slot.rb" => {
      class: :equal,
      notices: [/line 4 .*`n` is plain RBS beside .* the neighbour binds/,
                /line 8 .*`return` is plain RBS beside .* the neighbour binds/]
    },
    "extrbs_mixed.rb" => { class: :equal, no_notices: true },
    "extrbs_misplaced.rb" => {
      class: :equal, notice: /line 8 .*is not spelled `# @extrbs` with one space after `#`, so it is not read/
    }
  }.freeze
end

module InlineReaderDifferential
  module_function

  def path(file)
    File.join(ROOT, FIXTURE_DIR, file)
  end

  # `[text, notices]` from one reader. A failed synthesis fails the row rather than reading as "no facts".
  def read(path, reader, require_magic_comment: false)
    outcome = Rigor::Plugin::RbsInline::Synthesizer.new(require_magic_comment: require_magic_comment, reader: reader)
                                                   .call(path)
    raise "#{reader} reader failed on #{path}: #{outcome[1]}" if outcome.is_a?(Array) && outcome[0] == :error

    outcome.is_a?(Array) ? [outcome[1], outcome[2]] : [outcome, []]
  end

  # The rendered RBS as sorted facts, by the normalisation `tool/inline_reader_diff.rb` shares.
  def facts(text, skeleton: true)
    InlineReaderDiff::Facts.facts(text, skeleton: skeleton)
  end

  def absent_or_equal?(fact, gem_facts)
    InlineReaderDiff::Facts.absent_or_equal?(fact, gem_facts)
  end

  # The raw upstream parser's facts, before any guard, as `[owner, kind, member, type]` (`[owner, kind, name]` for
  # a class or module).
  def raw_facts(path)
    source = File.read(path)
    parsed = RBS::InlineParser.parse(RBS::Buffer.new(name: path, content: source), Prism.parse(source))
    [].tap { |out| parsed.declarations.each { |node| raw_node_facts(node, "", out) } }.sort
  end

  def raw_node_facts(node, owner, out)
    ruby = RBS::AST::Ruby
    case node
    when ruby::Declarations::ClassDecl, ruby::Declarations::ModuleDecl then raw_module_facts(node, owner, out)
    when ruby::Declarations::ConstantDecl
      out << [owner, "constant", node.constant_name.to_s, node.type.to_s]
    when ruby::Members::DefMember then out << raw_def_fact(node, owner)
    when ruby::Members::AttributeMember
      kind = "attr_#{raw_kind(node).delete_prefix('attr')}"
      node.names.each { |attr| out << [owner, kind, attr.to_s, (node.type || "untyped").to_s] }
    when ruby::Members::MixinMember
      out << [owner, raw_kind(node), node.module_name.to_s, node.type_args.join(", ")]
    end
  end

  def raw_module_facts(node, owner, out)
    class_decl = node.is_a?(RBS::AST::Ruby::Declarations::ClassDecl)
    name = [owner, (class_decl ? node.class_name : node.module_name).to_s].reject(&:empty?).join("::")
    out << [owner, class_decl ? "class" : "module", name]
    node.members.each { |member| raw_node_facts(member, name, out) }
  end

  def raw_def_fact(node, owner)
    [owner, node.kind == :singleton ? "def.self" : "def", node.name.to_s,
     node.overloads.map { |overload| overload.method_type.to_s }.join(" | ")]
  end

  # `AttrReaderMember` -> `attrreader`, `IncludeMember` -> `include`.
  def raw_kind(node)
    node.class.name.split("::").last.delete_suffix("Member").downcase
  end

  # The guarded facts in the raw facts' shape.
  def guarded_facts(path)
    facts(read(path, :builtin).first, skeleton: false).map do |fact|
      %w[class module].include?(fact[1]) ? fact[0, 3] : fact[0, 4]
    end.sort
  end

  # An `absent` row's control: the file without its first line, or without the magic-comment requirement.
  def control_facts(file, row, dir)
    control = path(file)
    if row[:control] == :strip_first_line
      control = File.join(dir, file)
      File.write(control, File.read(path(file)).lines.drop(1).join)
    end
    %i[builtin gem].map { |reader| facts(read(control, reader).first) }
  end
end

RSpec.describe "plugins/rigor-rbs-inline: built-in reader against the gem (ADR-141 WD6)" do
  before { Rigor::Plugin.unregister! }
  after { Rigor::Plugin.unregister! }

  it "drives every tracked fixture from one table, and the table names no file that is not there" do
    tracked = TrackedFiles.call(InlineReaderDifferential::ROOT, InlineReaderDifferential::FIXTURE_DIR)
                          .map { |path| File.basename(path.dup.force_encoding("UTF-8")) }

    expect(tracked.sort).to eq(InlineReaderDifferential::ROWS.keys.sort)
  end

  InlineReaderDifferential::ROWS.each do |file, row|
    describe file do
      let(:magic) { row.fetch(:require_magic_comment, false) }
      let(:builtin_read) do
        InlineReaderDifferential.read(InlineReaderDifferential.path(file), :builtin, require_magic_comment: magic)
      end
      let(:gem_text) do
        InlineReaderDifferential.read(InlineReaderDifferential.path(file), :gem, require_magic_comment: magic).first
      end
      let(:builtin) { InlineReaderDifferential.facts(builtin_read.first) }
      let(:gem) { InlineReaderDifferential.facts(gem_text) }

      case row[:class]
      when :equal
        it "declares the same facts on both readers, and some" do
          expect(builtin).not_to be_empty
          expect(builtin).to eq(gem)
        end
      when :builtin_notice
        it "declares on the built-in reader a subset of the gem's facts" do
          expect(gem).not_to be_empty
          expect(builtin.reject { |fact| InlineReaderDifferential.absent_or_equal?(fact, gem) }).to eq([])
        end

        if row[:expected]
          it("declares exactly the row's facts on the built-in reader") { expect(builtin).to eq(row[:expected].sort) }
        end
      when :gem_defect
        it "declares the row's facts on the built-in reader, and others on the gem" do
          expect(builtin).to eq(row.fetch(:expected).sort)
          expect(gem).not_to eq(builtin)
        end
      when :absent
        it "contributes nothing on either reader, where the control contributes on both" do
          expect([builtin_read.first, gem_text]).to eq([nil, nil])
          controls = Dir.mktmpdir("rigor-inline-differential-") do |dir|
            InlineReaderDifferential.control_facts(file, row, dir)
          end
          expect(controls).to all(satisfy { |facts| !facts.empty? })
          expect(controls.first).to eq(controls.last)
        end
      else
        raise "unknown row class #{row[:class]}"
      end

      it("emits the row's notice") { expect(builtin_read.last).to include(match(row[:notice])) } if row[:notice]
      if row[:notices]
        it("emits exactly the row's notices") do
          expect(builtin_read.last).to match_array(row[:notices].map { |notice| match(notice) })
        end
      end
      it("emits no notice") { expect(builtin_read.last).to eq([]) } if row[:no_notices]

      if row[:raw_pin]
        it "differs from the raw upstream parser, so the guard is live (flip when upstream fixes it)" do
          raw = InlineReaderDifferential.raw_facts(InlineReaderDifferential.path(file))

          expect(raw).not_to be_empty
          expect(InlineReaderDifferential.guarded_facts(InlineReaderDifferential.path(file))).not_to eq(raw)
        end
      end
    end
  end
end
