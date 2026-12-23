# frozen_string_literal: true

require "fileutils"
require "tmpdir"

require "rigor/navigation"
require "rigor/configuration"
require "rigor/language_server"
require_relative "../../support/must_not_break_corpus"

# ADR-142 rule 1, issue #4179 — for the same files on disk and the same position, the `bound` rows of
# `rigor references` are what `textDocument/references` answers with the typing deadline lifted, and a refusal is
# the editor's. Asked at every `def` and call of the name in every must-not-break fixture, which is the references
# witnesses' corpus as well.
RSpec.describe Rigor::Navigation::Project do
  before { stub_const("Rigor::LanguageServer::ReferencesProvider::TYPING_DEADLINE", nil) }

  def in_project(fixture)
    Dir.mktmpdir("rigor-references-equality") do |tmp|
      root = File.join(File.realpath(tmp), fixture.id)
      FileUtils.cp_r(fixture.dir, root)
      File.write(File.join(root, ".rigor.yml"), "paths:\n  - #{root}\n")
      yield root, Rigor::Configuration.load(File.join(root, ".rigor.yml"))
    end
  end

  # `[path, line, byte column]` of every `def` and call of `name` the scan finds in the fixture.
  def cursors(root, name)
    rows = Rigor::References::OccurrenceScan.new(root).scan(name).rows
    rows.select { |row| row.verdict.nil? && %i[def call attr_write call_target compound_write].include?(row.shape) }
        .map do |row|
      before = File.binread(File.join(root, row.path)).byteslice(0, row.range.begin)
      [row.path, before.count("\n") + 1, before.bytesize - (before.rindex("\n") || -1)]
    end
  end

  def command_answer(project, root, cursor)
    path, line, column = cursor
    target = Rigor::Navigation::Target::Position.new(File.join(root, path), line, column)
    answer = project.references(target, view: { limit: 100_000 })
    return answer.reason if answer.status == :refused

    answer.listing.groups.select { |group| group.verdict == :bound }.flat_map(&:rows)
          .map { |row| "#{row.path}:#{row.line}:#{row.column}" }.sort
  end

  # The editor's provider over `configuration`, its refusal lines gathered into `logged`.
  def editor(configuration, logged)
    table = Rigor::LanguageServer::BufferTable.new
    context = Rigor::LanguageServer::ProjectContext.new(configuration: configuration)
    provider = Rigor::LanguageServer::ReferencesProvider.new(buffer_table: table, project_context: context,
                                                             log: ->(line) { logged << line })
    [provider, table]
  end

  def editor_answer((provider, table), configuration, root, cursor)
    path, line, column = cursor
    uri = "file://#{File.join(root, path)}"
    bytes = File.binread(File.join(root, path)).force_encoding(Encoding::UTF_8)
    table.open(uri: uri, bytes: bytes, version: 1)
    head = bytes.lines.fetch(line - 1).byteslice(0, column - 1)
    locations = Rigor::LanguageServer::RequestScope.run(configuration) do
      provider.provide(uri: uri, line: line - 1, character: head.encode(Encoding::UTF_16LE).bytesize / 2,
                       include_declaration: true)
    end
    table.close(uri: uri)
    return nil if locations.nil?

    locations.map do |location|
      start = location.fetch(:range).fetch(:start)
      "#{location.fetch(:uri).delete_prefix("file://#{root}/")}:#{start[:line] + 1}:#{start[:character] + 1}"
    end.sort
  end

  MustNotBreakCorpus.all.each do |fixture|
    it "answers the editor's bound rows and refusals at every cursor of #{fixture.id}" do
      in_project(fixture) do |root, configuration|
        project = described_class.new(configuration: configuration, root: root)
        logged = []
        asked = editor(configuration, logged)

        cursors(root, fixture.spec.fetch("name")).each do |cursor|
          command = command_answer(project, root, cursor)

          logged.clear
          theirs = editor_answer(asked, configuration, root, cursor) || logged.fetch(0)[/null \((.+)\) for/, 1].to_sym

          expect([cursor, command]).to eq([cursor, theirs])
        end
      end
    end
  end

  it "has cursors that answer rows and cursors that refuse, over the corpus" do
    answers = MustNotBreakCorpus.all.first(12).flat_map do |fixture|
      in_project(fixture) do |root, configuration|
        project = described_class.new(configuration: configuration, root: root)
        cursors(root, fixture.spec.fetch("name")).map { |cursor| command_answer(project, root, cursor) }
      end
    end

    expect(answers.grep(Array).reject(&:empty?)).not_to be_empty
    expect(answers.grep(Symbol)).not_to be_empty
  end
end
