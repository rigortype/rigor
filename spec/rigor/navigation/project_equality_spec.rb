# frozen_string_literal: true

require "rigor/navigation"
require_relative "../../support/definition_typed_witness_fixtures"

# ADR-142 — for the same files on disk and the same position, `rigor definition` and `textDocument/definition` read
# one computation (`docs/internal-spec/navigation.md`). Each case is asked both ways: the sites as `file:line`, or
# the refusal's reason.
RSpec.describe Rigor::Navigation::Project do
  # A subset of the definition witnesses' fixtures, since all of them take over a minute: the typed lane's core
  # calls, which answer and refuse, and every fourth of the syntactic lane's seed probes.
  def typed = DefinitionTypedWitnessFixtures::CORE

  def probes = DefinitionWitnessFixtures::SEEDS.each_slice(4).map(&:first)

  def place(source, needle, nth, offset)
    before = source[0, source.enum_for(:scan, needle).map { Regexp.last_match.begin(0) }.fetch(nth) + offset]
    [before.count("\n") + 1, before[/[^\n]*\z/]]
  end

  # `[command, editor]` answers at the place `head` into line `line` of `name`.
  def both(files, name:, line:, head:, paths: ["."])
    DefinitionPositionWitness.on_disk(files, paths: paths) do |dir, context|
      file = File.join(dir, name)
      command = command_answer(context.configuration, dir, file, line, head)
      [command, editor_answer(context, dir, file, files.fetch(name), line, head)]
    end
  end

  def command_answer(configuration, dir, file, line, head)
    target = Rigor::Navigation::Target::Position.new(file, line, head.bytesize + 1)
    answer = described_class.new(configuration: configuration, root: dir).definition(target)
    answer.status == :ok ? answer.sites.map { |site| "#{site.path}:#{site.line}" } : answer.reason
  end

  def editor_answer(context, dir, file, source, line, head)
    character = head.encode(Encoding::UTF_16LE).bytesize / 2
    locations, log = DefinitionPositionWitness.provide(context, "file://#{file}", source,
                                                       line: line - 1, character: character)
    return log.fetch(0)[/null \((\w+)\)/, 1].to_sym if locations.nil?

    locations.map { |at| "#{at[:uri].delete_prefix("file://#{dir}/")}:#{at[:range][:start][:line] + 1}" }
  end

  def differing(cases) = cases.filter_map { |id, pair| [id, *pair] unless pair.first == pair.last }

  it "answers the editor's sites and refusals at every typed-lane fixture's call" do
    asked = typed.to_h do |fixture|
      name, source = fixture.files.first
      line, head = place(source, fixture.needle, fixture.nth, fixture.offset)
      [fixture.id, both(fixture.files, name: name, line: line, head: head, paths: fixture.paths)]
    end

    expect(differing(asked)).to eq([])
    answers = asked.values.map(&:first)
    expect(answers.grep(Array)).not_to be_empty
    expect(answers.grep(Symbol)).not_to be_empty
  end

  it "answers the editor's sites and refusals at every syntactic-lane fixture's probe" do
    asked = probes.to_h do |fixture|
      files = DefinitionPositionWitness.sources(fixture)
      name, source = files.to_a.last
      line = source.lines.size - 1
      head = source.lines.fetch(line - 1)[/\A.*?= /]
      [fixture.id, both(files, name: name, line: line, head: head)]
    end

    expect(differing(asked)).to eq([])
  end

  # The command installs the target itself (`CLI::Command#with_configuration`); another caller of this class does
  # not. A block argument in an index assignment is a syntax error from Ruby 3.4.
  it "parses the files for the configured target Ruby" do
    old = "class Old\n  def f(a, b)\n    a[0, &b] = 1\n  end\nend\n"
    DefinitionPositionWitness.on_disk({ "a.rb" => old }, config: "target_ruby: \"3.3\"\n") do |dir, context|
      project = described_class.new(configuration: context.configuration, root: dir)
      answer = project.definition(Rigor::Navigation::Target.parse("Old#f"))

      expect(answer.sites.map(&:line)).to eq([2]), answer.reason.to_s
    end
  end

  it "answers the editor's site for a local" do
    command, editor = both({ "a.rb" => "value = 1\nputs value\n" }, name: "a.rb", line: 2, head: "puts ")

    expect([command, editor]).to eq([["a.rb:1"], ["a.rb:1"]])
  end
end
