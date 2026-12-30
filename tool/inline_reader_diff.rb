#!/usr/bin/env ruby
# frozen_string_literal: true

# The inline-RBS reader differential over a whole project (ADR-141 WD6): run the `rbs-inline` plugin's synthesizer
# under both readers, the `rbs-inline` gem and the built-in `RBS::InlineParser`, over every `.rb` file of a
# checkout, and report where they disagree. It is a measuring tool for rbs bumps and release prep, not CI; the
# gate is `spec/integration/plugins/rbs_inline_reader_differential_spec.rb`, whose fact normalisation lives here
# ({Facts}) so the two cannot drift.
#
#   bundle exec ruby tool/inline_reader_diff.rb [--require-magic-comment] [--json FILE] PROJECT_DIR...
#
# It runs no engine and writes nothing into the project: each reader renders RBS text, and the text is compared as
# facts, so formatting and echoed comments do not count. A survey checkout can be read in place.
#
# ## What a row says
#
# Per file where anything differs:
# - which readers contribute (render non-empty RBS);
# - `builtin-new`: a built-in fact the gem does not declare, and that is not merely the gem's fact with something
#   left out ({Facts.absent_or_equal?}). Each one is a wrong fact on one side, the built-in's or the gem's, and is
#   adjudicated by hand; the gate's `gem_defect` rows are the known gem side.
# - `gem-only`: a gem fact the built-in does not declare as such: a construct the built-in dropped (it should
#   carry a notice) or declares otherwise (it then also has a `builtin-new` fact).
# - the built-in reader's notices, by kind, and either reader's error (ADR-32 WD6 fail-soft).
#
# The summary counts files, contributions on each side, files with differences, notices by kind on each side, and
# errors. A notice's kind is its first sentence with line numbers and backquoted text folded.
#
# What it does not measure: anything the engine does with the text. A dropped annotation can still move a
# diagnostic, and a declaration both readers render alike can still fail a class build. `rigor check` A/B runs are
# the measurement for that (`docs/agents/measurement.md` § "Inline-RBS reader differential").

require "json"
require "optparse"
require "rbs"

# Both readers over one project, and the normalisation the WD6 gate shares.
module InlineReaderDiff
  ROOT = File.expand_path("..", __dir__)
  PLUGIN_LIB = File.join(ROOT, "plugins/rigor-rbs-inline/lib")
  SKIPPED_DIRS = %w[.git .rigor vendor node_modules tmp].freeze

  # The rendered RBS of one reader as sorted facts `[owner, kind, member, type, visibility, annotations]`, read back
  # by `RBS::Parser`. The parameter list of a member marked `%a{rigor:v1:inferred-signature}` is not a fact: the
  # engine reads such a member's arity off the `def` itself, and the readers spell the placeholder differently.
  module Facts
    SIGNATURE_MARKER = "rigor:v1:inferred-signature"
    PROVENANCE_MARKERS = ["rigor:v1:inferred-return", SIGNATURE_MARKER].freeze
    # ADR-141 WD3 — a class the built-in reader declares by name only. Its fact keeps the marker, which
    # {.absent_or_equal?} reads; `rigor:v1:annotation-not-read` says what a tool may write, not what the type is,
    # and is no fact.
    OPAQUE_MARKER = "rigor:v1:opaque"
    NOT_READ_MARKER = "rigor:v1:annotation-not-read"
    DEF_KINDS = { instance: "def", singleton: "def.self", singleton_instance: "def.self?" }.freeze

    module_function

    # `skeleton:` folds the parameter list of an inferred-signature member away. Each `use` clause is a fact
    # (`["", "use", "Ledger::Entry as E", …]`) beside a declaration, since it decides what the names in it mean; a
    # file that renders imports and nothing else declares nothing.
    def facts(text, skeleton: true)
      return [] if text.nil? || text.empty?

      _, directives, declarations = RBS::Parser.parse_signature(RBS::Buffer.new(name: "(differential)", content: text))
      out = []
      declarations.each { |decl| declaration_facts(decl, "", skeleton, out) }
      out.concat(use_facts(directives)) unless out.empty?
      out.sort
    end

    def use_facts(directives)
      directives.grep(RBS::AST::Directives::Use).flat_map(&:clauses).map do |clause|
        spelling = if clause.is_a?(RBS::AST::Directives::Use::WildcardClause)
                     "#{clause.namespace}*"
                   else
                     [clause.type_name, clause.new_name].compact.join(" as ")
                   end
        ["", "use", spelling, "", "public", []]
      end
    end

    def declaration_facts(decl, owner, skeleton, out)
      case decl
      when RBS::AST::Declarations::Class, RBS::AST::Declarations::Module, RBS::AST::Declarations::Interface
        module_facts(decl, owner, skeleton, out)
      when RBS::AST::Declarations::Constant
        out << [owner, "constant", decl.name.to_s, decl.type.to_s, "public", []]
      when RBS::AST::Declarations::ClassAlias, RBS::AST::Declarations::ModuleAlias
        out << [owner, "class-alias", decl.new_name.to_s, decl.old_name.to_s, "public", []]
      when RBS::AST::Declarations::TypeAlias
        out << [owner, "type", decl.name.to_s, decl.type.to_s, "public", []]
      else
        raise "the differential normaliser has no rule for #{decl.class}"
      end
    end

    def module_facts(decl, owner, skeleton, out)
      name = [owner, decl.name.to_s].reject(&:empty?).join("::")
      out << if decl.is_a?(RBS::AST::Declarations::Class)
               [owner, "class", name, super_spelling(decl.super_class), "public", opaque_marker(decl)]
             elsif decl.is_a?(RBS::AST::Declarations::Interface)
               [owner, "interface", name, decl.type_params.join(", "), "public", []]
             else
               [owner, "module", name, decl.self_types.empty? ? "" : ": #{decl.self_types.join(', ')}", "public",
                opaque_marker(decl)]
             end
      section = "public"
      decl.members.each do |member|
        case member
        when RBS::AST::Members::Private then section = "private"
        when RBS::AST::Members::Public then section = "public"
        when RBS::AST::Declarations::Base then declaration_facts(member, name, skeleton, out)
        else out << member_fact(member, name, section, skeleton) unless constructor_alias?(member)
        end
      end
    end

    # The built-in reader's `self.[]` beside a `Data.define` / `Struct.new` class's `new` (#4298). Ruby defines it,
    # so it states nothing the gem's class leaves unsaid.
    def constructor_alias?(member)
      member.is_a?(RBS::AST::Members::Alias) && member.kind == :singleton && member.new_name == :[] &&
        member.old_name == :new && member.annotations.map(&:string).include?(SIGNATURE_MARKER)
    end

    def member_fact(member, owner, section, skeleton)
      case member
      when RBS::AST::Members::MethodDefinition then method_fact(member, owner, section, skeleton)
      when RBS::AST::Members::Attribute then attribute_fact(member, owner, section)
      when RBS::AST::Members::Mixin
        [owner, member.class.name.split("::").last.downcase, member.name.to_s, member.args.join(", "), "public", []]
      when RBS::AST::Members::InstanceVariable
        [owner, "ivar", member.name.to_s, member.type.to_s, "public", []]
      when RBS::AST::Members::Alias
        [owner, member.kind == :singleton ? "alias.self" : "alias", member.new_name.to_s, member.old_name.to_s,
         "public", []]
      else
        raise "the differential normaliser has no rule for #{member.class}"
      end
    end

    def super_spelling(sup)
      return "" if sup.nil?

      "< #{sup.name}#{"[#{sup.args.join(', ')}]" unless sup.args.empty?}"
    end

    def opaque_marker(decl)
      decl.annotations.map(&:string).include?(OPAQUE_MARKER) ? [OPAQUE_MARKER] : []
    end

    def method_fact(member, owner, section, skeleton)
      annotations = (member.annotations.map(&:string) - [NOT_READ_MARKER]).sort
      type = skeleton && annotations.include?(SIGNATURE_MARKER) ? skeleton_type(member) : method_type(member)
      [owner, DEF_KINDS.fetch(member.kind), member.name.to_s, type, visibility(member, section), annotations]
    end

    def attribute_fact(member, owner, section)
      kind = "attr_#{member.class.name.split('::').last.delete_prefix('Attr').downcase}"
      kind += ".self" if member.kind == :singleton
      [owner, kind, member.name.to_s, member.type.to_s, visibility(member, section),
       (member.annotations.map(&:string) - [NOT_READ_MARKER]).sort]
    end

    def method_type(member)
      type = member.overloads.map do |overload|
        [*overload.annotations.map { |a| "%a{#{a.string}}" }, overload.method_type.to_s].join(" ")
      end.join(" | ")
      member.overloading? ? "#{type} | ..." : type
    end

    # An inferred-signature member keeps only its block, which an annotation may have written.
    def skeleton_type(member)
      blocks = member.overloads.filter_map { |overload| overload.method_type.block }.map do |block|
        function = RBS::MethodType.new(type_params: [], type: block.type, block: nil, location: nil)
        "#{'?' unless block.required}{ #{function} }"
      end
      "<skeleton>#{blocks.join}"
    end

    def visibility(member, section)
      (member.visibility || (member.kind == :instance ? section : "public")).to_s
    end

    # Whether the built-in `fact` is one the gem declares, or the gem's with something left out: an
    # inferred-signature skeleton in place of a member's type (same visibility), fewer of its annotations (never a
    # provenance marker), or a module without the self-types the gem read.
    def absent_or_equal?(fact, gem_facts)
      gem_facts.include?(fact) ||
        (fact[5].include?(SIGNATURE_MARKER) && gem_facts.any? { |other| skeleton_of?(fact, other) }) ||
        gem_facts.any? { |other| fewer_annotations?(fact, other) } ||
        gem_facts.any? { |other| module_without_self_type?(fact, other) } ||
        gem_facts.any? { |other| opaque_of?(fact, other) }
    end

    # A name the built-in reader declares and says nothing else of (`rigor:v1:opaque`, or a type alias of
    # `untyped`), which the gem declares as a class, module or alias of the same name.
    def opaque_of?(fact, other)
      return false unless other[0, 3] == fact[0, 3] && other[4] == fact[4]

      fact[1] == "type" ? fact[3] == "untyped" : fact[5] == [OPAQUE_MARKER] && %w[class module].include?(other[1])
    end

    # A built-in skeleton where the gem has a type: same member and visibility, and no provenance marker the gem
    # carries is missing (a skeleton without `inferred-return` would claim a return the gem says was defaulted).
    def skeleton_of?(fact, other)
      other[0, 3] == fact[0, 3] && other[4] == fact[4] && !(other[5] - fact[5]).intersect?(PROVENANCE_MARKERS)
    end

    # The built-in reader dropped an annotation the gem read (`%a{pure}`, an `@extrbs` refinement), but neither
    # provenance marker: a member missing one would claim a type the gem says was defaulted.
    def fewer_annotations?(fact, other)
      other[0, 5] == fact[0, 5] && (fact[5] - other[5]).empty? && !(other[5] - fact[5]).intersect?(PROVENANCE_MARKERS)
    end

    # A module whose self-type the built-in reader dropped (`@rbs module-self Foo`): fewer constraints, not other
    # ones. A class has no such fold: a superclass left out is `Object`, a different claim.
    def module_without_self_type?(fact, other)
      fact[1] == "module" && fact[3] == "" && other[0, 3] == fact[0, 3] && other[4] == fact[4] && other[5] == fact[5]
    end
  end

  # One reader's answer for one file, from the synthesizer's return contract.
  Reading = Data.define(:text, :notices, :error) do
    def contributes? = !text.to_s.strip.empty?
  end

  module_function

  def reading(outcome)
    case outcome
    in nil then Reading.new(text: nil, notices: [], error: nil)
    in String then Reading.new(text: outcome, notices: [], error: nil)
    in [:error, message] then Reading.new(text: nil, notices: [], error: message.to_s)
    in [:ok, text, notices] then Reading.new(text: text, notices: Array(notices).map(&:to_s), error: nil)
    end
  end

  # The row for one file.
  def compare(path, gem:, builtin:)
    gem_facts, gem_error = facts_of(gem)
    builtin_facts, builtin_error = facts_of(builtin)
    {
      path: path,
      gem: gem.contributes?,
      builtin: builtin.contributes?,
      builtin_new: builtin_facts.reject { |fact| Facts.absent_or_equal?(fact, gem_facts) },
      gem_only: gem_facts - builtin_facts,
      notices: builtin.notices,
      gem_notices: gem.notices,
      errors: { gem: gem_error, builtin: builtin_error }.compact
    }
  end

  def facts_of(reading)
    return [[], reading.error] if reading.error

    [Facts.facts(reading.text), nil]
  rescue RBS::ParsingError, RuntimeError => e
    [[], "rendered RBS does not normalise: #{e.class}: #{e.message.lines.first.to_s.strip}"]
  end

  # A notice's first sentence with line numbers and backquoted text folded, so one construct is one kind.
  def notice_kind(message)
    first = message.split(/(?<=[.;])\s/).first.to_s
    first.gsub(/`[^`]*`/, "`…`").gsub(/\(`…`\)/, "").gsub(/\d+/, "N").squeeze(" ").strip
  end

  def summary(rows, files:)
    { files: files, **contribution_counts(rows), **difference_counts(rows),
      builtin_notices: tally_kinds(rows.flat_map { |row| row[:notices] }),
      gem_notices: tally_kinds(rows.flat_map { |row| row[:gem_notices] }),
      builtin_errors: rows.count { |row| row[:errors].key?(:builtin) },
      gem_errors: rows.count { |row| row[:errors].key?(:gem) } }
  end

  def contribution_counts(rows)
    { gem_contributes: rows.count { |row| row[:gem] }, builtin_contributes: rows.count { |row| row[:builtin] },
      builtin_only_files: rows.count { |row| row[:builtin] && !row[:gem] },
      gem_only_files: rows.count { |row| row[:gem] && !row[:builtin] } }
  end

  def difference_counts(rows)
    { files_with_builtin_new_facts: rows.count { |row| row[:builtin_new].any? },
      builtin_new_facts: rows.sum { |row| row[:builtin_new].size },
      files_with_gem_only_facts: rows.count { |row| row[:gem_only].any? },
      gem_only_facts: rows.sum { |row| row[:gem_only].size } }
  end

  def tally_kinds(messages)
    messages.map { |message| notice_kind(message) }.tally.sort_by { |kind, count| [-count, kind] }.to_h
  end

  def ruby_files(dir)
    Dir.glob("**/*.rb", base: dir).reject { |rel| rel.split("/").intersect?(SKIPPED_DIRS) }.sort
  end

  # Both readers over every `.rb` file of `dir`. A row is kept when either reader contributes or anything differs, so
  # the summary's contribution counts are whole; a file neither reader touches is only counted.
  def project(dir, require_magic_comment: false)
    gem = Rigor::Plugin::RbsInline::Synthesizer.new(require_magic_comment: require_magic_comment, reader: :gem)
    builtin = Rigor::Plugin::RbsInline::Synthesizer.new(require_magic_comment: require_magic_comment,
                                                        reader: :builtin)
    files = ruby_files(dir)
    rows = files.filter_map do |rel|
      path = File.join(dir, rel)
      row = compare(rel, gem: reading(gem.call(path)), builtin: reading(builtin.call(path)))
      row if row[:gem] || row[:builtin] || interesting?(row)
    end
    { dir: dir, rows: rows, summary: summary(rows, files: files.size) }
  end

  def interesting?(row)
    row[:gem] != row[:builtin] || row[:builtin_new].any? || row[:gem_only].any? || row[:notices].any? ||
      row[:gem_notices].any? || row[:errors].any?
  end

  def print_report(result, out)
    out.puts "## #{result[:dir]}"
    result[:rows].select { |row| interesting?(row) }.each { |row| print_row(row, out) }
    out.puts JSON.pretty_generate(result[:summary])
  end

  def print_row(row, out)
    out.puts "#{row[:path]}: gem=#{row[:gem] ? 'yes' : 'no'} builtin=#{row[:builtin] ? 'yes' : 'no'}"
    row[:builtin_new].each { |fact| out.puts "  builtin-new #{fact.inspect}" }
    row[:gem_only].each { |fact| out.puts "  gem-only    #{fact.inspect}" }
    row[:notices].each { |notice| out.puts "  notice      #{notice}" }
    row[:gem_notices].each { |notice| out.puts "  gem-notice  #{notice}" }
    row[:errors].each { |side, error| out.puts "  error(#{side}) #{error}" }
  end

  def main(argv, out: $stdout)
    options = { require_magic_comment: false, json: nil }
    dirs = OptionParser.new do |opts|
      opts.banner = "usage: ruby tool/inline_reader_diff.rb [--require-magic-comment] [--json FILE] PROJECT_DIR..."
      opts.on("--require-magic-comment") { options[:require_magic_comment] = true }
      opts.on("--json FILE") { |file| options[:json] = file }
    end.parse(argv)
    abort "name at least one PROJECT_DIR" if dirs.empty?

    $LOAD_PATH.unshift(PLUGIN_LIB) unless $LOAD_PATH.include?(PLUGIN_LIB)
    require "rigor"
    require "rigor-rbs-inline"
    results = dirs.map do |dir|
      project(File.expand_path(dir), require_magic_comment: options[:require_magic_comment])
        .tap { |result| print_report(result, out) }
    end
    File.write(options[:json], JSON.pretty_generate(results)) if options[:json]
    0
  end
end

exit InlineReaderDiff.main(ARGV) if $PROGRAM_NAME == __FILE__
