# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "rigor/configuration"
require "rigor/language_server"
require_relative "ruby_run"

# The position-level questions of `spec/integration/definition_position_witness_spec.rb` (#143 S3): one witness
# fixture as a project on disk, asked through `LanguageServer::DefinitionProvider` at a real cursor, beside the
# location Ruby reports for the same method.
#
# The cursor is a self call of the fixture's method, written in a `def` that a probe appended to the fixture's last
# file adds to the fixture's class through `class_eval`: discovery files that `def` under the class, on the
# fixture's side, the probe declares nothing else, and no line of the fixture moves. The spec holds the candidate
# set of the probed project equal to the fixture's own.
module DefinitionPositionWitness
  module_function

  def probe_source(fixture)
    receiver = fixture.side == :singleton ? "self." : ""
    "#{fixture.klass}.class_eval do\n  def #{receiver}rigor_probe = #{fixture.name}\nend\n"
  end

  # The fixture's files, the last one with the probe appended when `probe`.
  def sources(fixture, probe: true)
    last = fixture.files.keys.last
    fixture.files.to_h { |name, source| [name, probe && name == last ? "#{source}#{probe_source(fixture)}" : source] }
  end

  # Writes the fixture under a new directory and yields `[dir, context]`.
  def project(fixture, probe: true)
    Dir.mktmpdir("rigor-definition-position-") do |dir|
      dir = File.realpath(dir)
      sources(fixture, probe: probe).each { |name, source| File.write(File.join(dir, name), source) }
      File.write(File.join(dir, ".rigor.yml"), "paths:\n  - .\n")
      configuration = Rigor::Configuration.load(File.join(dir, ".rigor.yml"))
      yield dir, Rigor::LanguageServer::ProjectContext.new(configuration: configuration)
    end
  end

  # What the provider answers at the probe's self call: `[["a.rb", line], ...]` (1-based lines) or the refusal
  # reason, as a Symbol read from the log line.
  def answer(fixture)
    project(fixture) do |dir, context|
      name, source = sources(fixture).to_a.last
      line = source.lines.size - 2
      locations, log = provide(context, "file://#{File.join(dir, name)}", source,
                               line: line, character: source.lines.fetch(line).index("= ") + 2)
      next log.fetch(0)[/null \((\w+)\)/, 1].to_sym if locations.nil?

      locations.map { |location| [File.basename(location.fetch(:uri)), location.dig(:range, :start, :line) + 1] }
    end
  end

  # What the provider answers in a project of `files` (one source, or `{name => source}`) with the cursor on an
  # occurrence of `needle` in `name` (the first file and the last occurrence by default, `offset` bytes in):
  # `["a.rb:line", ...]` (1-based) or the refusal reason. `paths` are the configuration's `paths:`; `config` is more
  # of it, as YAML lines.
  def ask(files, needle, name: nil, nth: -1, offset: 0, paths: ["."], config: "")
    files = { "a.rb" => files } if files.is_a?(String)
    name ||= files.keys.fetch(0)
    source = files.fetch(name)
    before = source[0, source.enum_for(:scan, needle).map { Regexp.last_match.begin(0) }.fetch(nth) + offset]
    on_disk(files, paths: paths, config: config) do |dir, context|
      locations, log = provide(context, "file://#{File.join(dir, name)}", source,
                               line: before.count("\n"), character: before[/[^\n]*\z/].size)
      next log.fetch(0)[/null \((\w+)\)/, 1].to_sym if locations.nil?

      locations.map { |at| "#{at.fetch(:uri).delete_prefix("file://#{dir}/")}:#{at.dig(:range, :start, :line) + 1}" }
    end
  end

  # Writes `files` under a new directory with a configuration over `paths` of it (all of it by default) and yields
  # `[dir, context]`.
  def on_disk(files, paths: ["."], config: "")
    Dir.mktmpdir("rigor-definition-ask-") do |dir|
      dir = File.realpath(dir)
      files.each do |file, source|
        FileUtils.mkdir_p(File.dirname(File.join(dir, file)))
        File.write(File.join(dir, file), source)
      end
      File.write(File.join(dir, ".rigor.yml"), "paths:\n#{paths.map { |path| "  - #{path}\n" }.join}#{config}")
      configuration = Rigor::Configuration.load(File.join(dir, ".rigor.yml"))
      yield dir, Rigor::LanguageServer::ProjectContext.new(configuration: configuration)
    end
  end

  # `[locations, log lines]` of one request on a fresh provider with `source` open at `uri`.
  def provide(context, uri, source, **position)
    table = Rigor::LanguageServer::BufferTable.new
    log = []
    provider = Rigor::LanguageServer::DefinitionProvider.new(buffer_table: table, project_context: context,
                                                             log: ->(line) { log << line })
    table.open(uri: uri, bytes: source, version: 1)
    [provider.provide(uri: uri, **position), log]
  end

  def worlds(fixture) = fixture.files.values.any? { |source| source.include?('ENV["Q"]') } ? [false, true] : [false]

  # Where Ruby finds the method, per world: `["a.rb", line]` for a location in the fixture's files, `:outside` for
  # one outside them (the prelude: a gem), `:unlocated` for a method Ruby reports no location for, and `:absent`
  # where Ruby finds no method.
  def ruby_locations(fixture)
    worlds(fixture).map do |world|
      Dir.mktmpdir("rigor-definition-truth-") do |dir|
        paths = fixture.files.map { |name, source| File.join(dir, name).tap { |path| File.write(path, source) } }
        truth = fixture.truth.sub(".owner", ".source_location")
        program = "#{'ENV["Q"] = "1"' if world}\n#{paths.map { |path| "load #{path.dump}" }.join("\n")}\n" \
                  "location = (#{truth})\n" \
                  "puts(location.is_a?(Array) ? location.join(':') : (location.nil? ? 'unlocated' : 'absent'))\n"
        file, line = RubyRun.stdout(program, prelude: fixture.prelude).chomp.split(":")
        next file.to_sym if line.nil?

        fixture.files.key?(File.basename(file)) ? [File.basename(file), line.to_i] : :outside
      end
    end
  end

  # How an answer stands against Ruby's locations: `:refused`, `:holds` (it contains every location Ruby reports
  # in the fixture's files, and Ruby reports none outside them) or `:wrong`.
  def verdict(answer, truths)
    return :refused if answer.is_a?(Symbol)

    truths.all? { |truth| truth == :absent || answer.include?(truth) } ? :holds : :wrong
  end
end
