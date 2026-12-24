# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "rigor/language_server"
require "rigor/configuration"

# ADR-134 WD7 (slice S1, issue #3493) — the position-index cache, tier 1. One slot per open document holds the
# buffer's parse and its scope index; a request is served from it while the buffer entry and the world token are the
# ones the index was built under, and rebuilds it otherwise. A hit answers what an uncached request answers now.
RSpec.describe Rigor::LanguageServer::PositionIndexCache do
  let(:dir) { File.realpath(Dir.mktmpdir("rigor-lsp-position-index-")) }
  let(:main_path) { File.join(dir, "lib", "main.rb") }
  let(:uri) { uri_of("lib/main.rb") }
  let(:all_hints) do
    { variableTypes: true, blockParameterTypes: true, returnTypes: true, parameterNames: true }
  end
  let(:main_source) do
    <<~RUBY
      class Main
        def run
          made = Maker.new.make
          valid = Lib.sep.valid_encoding?
          text = "abc".center(10)
          [made, valid, text]
        end
      end
    RUBY
  end
  let(:lib_body) { "class Lib\n  def self.sep\n    \"\\xFF\"\n  end\nend\n" }

  around do |example|
    Dir.chdir(dir) { example.run }
  ensure
    FileUtils.rm_rf(dir)
  end

  before do
    write("lib/maker.rb", "class Maker\n  def make = \"s\"\nend\n")
    write("lib/lib.rb", "# encoding: utf-8\n#{lib_body}")
    write("lib/other.rb", "class Other\n  def other = 1\nend\n")
    write("lib/main.rb", main_source)
  end

  def write(rel, text)
    path = File.join(dir, rel)
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, text)
  end

  def uri_of(rel) = "file://#{File.join(dir, rel)}"

  def configuration(extra = {}) = Rigor::Configuration.new({ "paths" => ["lib"] }.merge(extra))

  # A server wired as `rigor lsp` wires its position providers, with every inlay-hint kind on and `lib/main.rb` open.
  def build_server(config = configuration)
    table = Rigor::LanguageServer::BufferTable.new
    context = Rigor::LanguageServer::ProjectContext.new(configuration: config)
    providers = %i[hover inlay_hint signature_help completion definition document_symbol selection_range
                   folding_range].to_h do |name|
      klass = Rigor::LanguageServer.const_get("#{name.to_s.split('_').map(&:capitalize).join}Provider")
      [:"#{name}_provider", klass.new(buffer_table: table, project_context: context)]
    end
    server = Rigor::LanguageServer::Server.new(buffer_table: table, project_context: context, log: ->(_) {},
                                               **providers)
    server.dispatch("initialize", { capabilities: {} })
    server.dispatch("initialized", {})
    server.dispatch("workspace/didChangeConfiguration", { settings: { rigor: { inlayHints: all_hints } } })
    open_document(server, "lib/main.rb")
    server
  end

  def open_document(server, rel, text = File.binread(File.join(dir, rel)))
    server.dispatch("textDocument/didOpen",
                    { textDocument: { uri: uri_of(rel), languageId: "ruby", version: 1, text: text } })
  end

  def change_document(server, rel, text, version)
    server.dispatch("textDocument/didChange",
                    { textDocument: { uri: uri_of(rel), version: version }, contentChanges: [{ text: text }] })
  end

  def position_of(needle, offset = 0, source: main_source)
    line = source.lines.index { |text| text.include?(needle) }
    { line: line, character: source.lines[line].index(needle) + offset }
  end

  def hover_type(hover) = hover[:contents][:value][/^(?:type: +|# (?:Type|Return)\n)(.*)$/, 1]

  def hover(server, needle, source: main_source, rel: "lib/main.rb", offset: 1)
    server.dispatch("textDocument/hover",
                    { textDocument: { uri: uri_of(rel) }, position: position_of(needle, offset, source: source) })
  end

  # A hover on the local `x` of a two-line document, which types it through the document's scope index.
  def hover_x(server, rel, source = "x = 1\nx\n")
    hover(server, "x\n", source: source, rel: rel, offset: 0)
  end

  def made_type(server, **) = hover_type(hover(server, "made =", **))

  def whole_file = { start: { line: 0, character: 0 }, end: { line: main_source.lines.size, character: 0 } }

  def hints(server) = server.dispatch("textDocument/inlayHint", { textDocument: { uri: uri }, range: whole_file })

  # Every position request, as the editor sends it against the open buffer.
  def position_requests
    document = { textDocument: { uri: uri } }
    {
      "textDocument/hover" => document.merge(position: position_of("made =", 1)),
      "textDocument/inlayHint" => document.merge(range: whole_file),
      "textDocument/signatureHelp" => document.merge(position: position_of("center(", 7)),
      "textDocument/completion" => document.merge(position: position_of(".center", 1)),
      "textDocument/definition" => document.merge(position: position_of("made, valid", 1)),
      "textDocument/documentSymbol" => document,
      "textDocument/selectionRange" => document.merge(positions: [position_of("made =", 1)]),
      "textDocument/foldingRange" => document
    }
  end

  def count_index_builds
    builds = 0
    allow(Rigor::Inference::ScopeIndexer).to receive(:index).and_wrap_original do |original, *args, **kwargs|
      builds += 1
      original.call(*args, **kwargs)
    end
    -> { builds }
  end

  # The answers a server that has cached nothing gives to the same requests now.
  def cold_answers(sources = { "lib/main.rb" => main_source })
    answers(build_cold_server(sources))
  end

  def build_cold_server(sources)
    server = build_server
    sources.each_with_index do |(rel, text), index|
      rel == "lib/main.rb" ? change_document(server, rel, text, 100 + index) : open_document(server, rel, text)
    end
    server
  end

  def answers(server, source: main_source)
    { made: made_type(server, source: source),
      valid: hover_type(hover(server, "valid =", source: source)),
      hints: server.dispatch("textDocument/inlayHint", { textDocument: { uri: uri }, range: whole_file }) }
  end

  describe "a repeated request on an unchanged buffer" do
    it "runs ScopeIndexer.index once across hover, inlayHint, signatureHelp and completion" do
      server = build_server
      builds = count_index_builds

      first = position_requests.to_h { |method, params| [method, server.dispatch(method, params)] }
      second = position_requests.to_h { |method, params| [method, server.dispatch(method, params)] }

      expect(first.values).to all(satisfy { |answer| !(answer.is_a?(Hash) && answer.key?(:error)) })
      expect(first.values_at("textDocument/hover", "textDocument/inlayHint", "textDocument/signatureHelp",
                             "textDocument/completion")).to all(satisfy { |answer| !answer.nil? && !answer.empty? })
      expect(second).to eq(first)
      expect(builds.call).to eq(1)
    end

    it "folds the discovery seed once" do
      server = build_server
      allow(Rigor::Protection::DiscoverySeed).to receive(:fold_for_buffer).and_call_original

      3.times { hover(server, "made =") }
      2.times { hints(server) }

      expect(Rigor::Protection::DiscoverySeed).to have_received(:fold_for_buffer).once
    end

    it "parses the buffer once for every provider that reads it as it stands" do
      server = build_server
      bytes = server.buffer_table[uri].bytes
      parses = 0
      # The buffer's own String: the fold parses a staged copy of it, and completion probes it with no file path.
      allow(Prism).to receive(:parse).and_wrap_original do |original, source, **options|
        parses += 1 if source.equal?(bytes) && options[:filepath] == main_path
        original.call(source, **options)
      end

      2.times { position_requests.each { |method, params| server.dispatch(method, params) } }

      expect(parses).to eq(1)
    end

    it "answers as a server that cached nothing" do
      server = build_server
      answers(server)

      expect(answers(server)).to eq(cold_answers)
      expect(made_type(server)).to eq('"s"')
    end

    it "builds the index for each call made outside a request scope, and keeps none" do
      server = build_server
      builds = count_index_builds
      position = position_of("made =", 1)

      2.times { server.hover_provider.provide(uri: uri, line: position[:line], character: position[:character]) }
      hover(server, "made =")

      expect(builds.call).to eq(3)
    end
  end

  describe "invalidation" do
    it "rebuilds after an edit to the buffer and answers from the new text" do
      server = build_server
      builds = count_index_builds
      hover(server, "made =")
      edited = main_source.sub("Maker.new.make", "Maker.new.make.size")

      change_document(server, "lib/main.rb", edited, 2)

      expect(made_type(server, source: edited)).to eq("1")
      expect(builds.call).to eq(2)
      expect(answers(server, source: edited)).to eq(answers(build_cold_server("lib/main.rb" => edited),
                                                            source: edited))
    end

    # No retain call runs between the entries here, so the slot's own identity test decides.
    it "finds a slot by the buffer entry's identity, not by its URI and version" do
      table = Rigor::LanguageServer::BufferTable.new
      context = Rigor::LanguageServer::ProjectContext.new(configuration: configuration)
      builds = count_index_builds
      parsed = lambda do |entry|
        Rigor::LanguageServer::RequestScope.run(context.configuration) do
          context.with_scope_index(main_path, entry) { |position| position.parse_result.source.source }
        end
      end
      first = table.open(uri: uri, bytes: "x = 1\n", version: 1)
      expect(parsed.call(first)).to eq("x = 1\n")

      edited = table.change(uri: uri, bytes: "x = 2\n", version: 2)
      expect(parsed.call(edited)).to eq("x = 2\n")
      reopened = table.open(uri: uri, bytes: "x = 2\n", version: 2)
      parsed.call(reopened)
      parsed.call(reopened)

      expect(builds.call).to eq(3)
    end

    it "rebuilds after another file the fold read changes on disk, with no notification" do
      server = build_server
      builds = count_index_builds
      expect(made_type(server)).to eq('"s"')

      write("lib/maker.rb", "class Maker\n  def make = 12\nend\n")

      expect(made_type(server)).to eq("12")
      expect(builds.call).to eq(2)
      expect(answers(server)).to eq(cold_answers)
    end

    it "rebuilds after a same-size rewrite of another file that keeps its mtime" do
      server = build_server
      maker = File.join(dir, "lib/maker.rb")
      mtime = File.mtime(maker)
      expect(made_type(server)).to eq('"s"')

      write("lib/maker.rb", "class Maker\n  def make = :s\nend\n")
      File.utime(mtime, mtime, maker)

      expect(File.mtime(maker)).to eq(mtime)
      expect(made_type(server)).to eq(":s")
    end

    it "rebuilds after a parse-affecting magic comment of another file changes on disk" do
      server = build_server
      builds = count_index_builds
      expect(hover_type(hover(server, "valid ="))).to eq("false")

      write("lib/lib.rb", "# encoding: binary\n#{lib_body}")

      expect(hover_type(hover(server, "valid ="))).to eq("true")
      expect(builds.call).to eq(2)
      expect(answers(server)).to eq(cold_answers)
    end

    it "rebuilds after a magic comment of the buffer itself changes" do
      server = build_server
      source = "x = \"lit\"\nx\n"
      open_document(server, "lib/fresh.rb", source)
      builds = count_index_builds
      hover_x(server, "lib/fresh.rb", source)
      frozen = "# frozen_string_literal: true\n#{source}"

      change_document(server, "lib/fresh.rb", frozen, 2)

      expect(hover_x(server, "lib/fresh.rb", frozen)).to include(:contents)
      expect(builds.call).to eq(2)
    end

    it "parses the buffer again when the target Ruby moves" do
      loaded = configuration("target_ruby" => "3.3")
      context = Rigor::LanguageServer::ProjectContext.new(configuration: loaded, configuration_loader: -> { loaded })
      entry = Rigor::LanguageServer::BufferTable.new.open(uri: uri, bytes: main_source, version: 1)
      parsed = context.parse_for(main_path, entry)
      expect(context.parse_for(main_path, entry).equal?(parsed)).to be(true)

      loaded = configuration("target_ruby" => "3.4")
      context.send(:reload_configuration)

      expect(context.parse_for(main_path, entry).equal?(parsed)).to be(false)
    end

    it "rebuilds after workspace/didChangeConfiguration" do
      server = build_server
      builds = count_index_builds
      hover(server, "made =")

      server.dispatch("workspace/didChangeConfiguration", { settings: { rigor: { inlayHints: all_hints } } })
      hover(server, "made =")

      expect(builds.call).to eq(2)
    end

    it "rebuilds after workspace/didChangeWatchedFiles" do
      server = build_server
      builds = count_index_builds
      hover(server, "made =")

      server.dispatch("workspace/didChangeWatchedFiles", { changes: [] })
      hover(server, "made =")

      expect(builds.call).to eq(2)
    end

    it "rebuilds when the configuration is reloaded with other content, and not when it is reloaded unchanged" do
      loaded = configuration
      table = Rigor::LanguageServer::BufferTable.new
      context = Rigor::LanguageServer::ProjectContext.new(configuration: loaded, configuration_loader: -> { loaded })
      entry = table.open(uri: uri, bytes: main_source, version: 1)
      builds = count_index_builds
      request = lambda do
        Rigor::LanguageServer::RequestScope.run(context.configuration) do
          context.with_scope_index(main_path, entry) { |position| position.index.size }
        end
      end
      request.call

      loaded = configuration
      context.send(:reload_configuration)
      request.call
      expect(builds.call).to eq(1)

      loaded = configuration("disable" => ["call.undefined-method"])
      context.send(:reload_configuration)
      request.call
      expect(builds.call).to eq(2)

      # The `effects:` block is not in `Configuration#to_h`; the token reads its identity beside it. The editor reads
      # it only under `lsp: true` (#3665).
      silenced = loaded.to_h
      loaded = configuration("disable" => ["call.undefined-method"], "effects" => { "lsp" => true, "check" => false })
      expect(loaded.to_h).to eq(silenced)
      context.send(:reload_configuration)
      request.call
      expect(builds.call).to eq(3)
    end

    # #3665 — `effects.lsp` is outside the identity digest, yet switching it switches editor collection:
    # `{lsp: true}` and `{}` digest alike under the editor configuration.
    it "rebuilds when the configuration is reloaded with only effects.lsp switched" do
      loaded = configuration("effects" => { "lsp" => true })
      table = Rigor::LanguageServer::BufferTable.new
      context = Rigor::LanguageServer::ProjectContext.new(configuration: loaded, configuration_loader: -> { loaded })
      entry = table.open(uri: uri, bytes: main_source, version: 1)
      builds = count_index_builds
      request = lambda do
        Rigor::LanguageServer::RequestScope.run(context.configuration) do
          context.with_scope_index(main_path, entry) { |position| position.index.size }
        end
      end
      request.call

      loaded = configuration("effects" => {})
      context.send(:reload_configuration)
      request.call
      expect(builds.call).to eq(2)
    end

    # ADR-124 WD2: another unsaved buffer is not an input of a request, so the uncached answer does not move and
    # the entry is served. The world reads it only through the required-feature set (#1700).
    it "serves the entry across an unsaved edit of another open buffer the fold does not read" do
      server = build_server
      open_document(server, "lib/maker.rb")
      builds = count_index_builds
      expect(made_type(server)).to eq('"s"')

      change_document(server, "lib/maker.rb", "class Maker\n  def make = 12\nend\n", 2)

      expect(made_type(server)).to eq('"s"')
      expect(builds.call).to eq(1)
      expect(answers(server)).to eq(cold_answers("lib/main.rb" => main_source,
                                                 "lib/maker.rb" => "class Maker\n  def make = 12\nend\n"))
    end

    it "rebuilds when an edit of another open buffer moves the required-feature set" do
      server = build_server
      open_document(server, "lib/maker.rb")
      builds = count_index_builds
      hover(server, "made =")

      change_document(server, "lib/maker.rb", "require \"prime\"\nclass Maker\n  def make = \"s\"\nend\n", 2)
      hover(server, "made =")

      expect(builds.call).to eq(2)
    end

    it "rebuilds once the other buffer is saved to disk" do
      server = build_server
      open_document(server, "lib/maker.rb")
      hover(server, "made =")
      change_document(server, "lib/maker.rb", "class Maker\n  def make = 12\nend\n", 2)

      write("lib/maker.rb", "class Maker\n  def make = 12\nend\n")
      server.dispatch("textDocument/didSave", { textDocument: { uri: uri_of("lib/maker.rb") } })

      expect(made_type(server)).to eq("12")
    end
  end

  # ADR-134 I8 — a hit equals an uncached request, over a script of edits and saves across two files.
  it "answers as a server that cached nothing after every step of an editing session" do
    server = build_server
    steps = [
      -> { write("lib/maker.rb", "class Maker\n  def make = 12\nend\n") },
      -> { write("lib/lib.rb", "# encoding: binary\n#{lib_body}") },
      -> { write("lib/maker.rb", "class Maker\n  def make = [1]\nend\n") },
      -> { write("lib/maker.rb", "class Maker\n  def make = [2]\nend\n") },
      -> { write("lib/lib.rb", "# encoding: utf-8\n#{lib_body}") },
      -> { write("lib/other.rb", "class Maker\n  def make = :reopened\nend\n") },
      -> { FileUtils.rm(File.join(dir, "lib/other.rb")) }
    ]

    seen = steps.map do |step|
      answers(server)
      step.call
      2.times { expect(answers(server)).to eq(cold_answers) }
      made_type(server)
    end

    expect(seen.uniq.size).to be > 3
  end

  describe "the stat tier" do
    def hashed_files
      hashed = []
      allow(Digest::SHA256).to receive(:file).and_wrap_original do |original, path|
        hashed << File.basename(path.to_s)
        original.call(path)
      end
      hashed
    end

    it "hashes no configured file on a repeated request" do
      server = build_server
      hover(server, "made =")
      hashed = hashed_files

      hover(server, "made =")

      expect(hashed).to be_empty
    end

    it "hashes every configured file on every request under cache.validation: digest" do
      server = build_server(configuration("cache" => { "validation" => "digest" }))
      hover(server, "made =")
      hashed = hashed_files

      hover(server, "made =")

      expect(hashed).to include("maker.rb", "lib.rb", "other.rb", "main.rb")
    end

    it "hashes every configured file while each one's mtime is a whole second" do
      server = build_server
      whole = Time.at(Time.now.to_i - 60)
      Dir[File.join(dir, "lib", "*.rb")].each { |path| File.utime(whole, whole, path) }
      hover(server, "made =")
      hashed = hashed_files

      hover(server, "made =")

      expect(hashed).to include("maker.rb", "lib.rb", "other.rb", "main.rb")
    end

    # A tree on two filesystems: the rule is each file's, not the set's.
    it "hashes a file whose mtime is a whole second beside files it validates by their stat" do
      server = build_server
      whole = Time.at(Time.now.to_i - 60)
      settled = Time.at(Time.now.to_i - 60, 123_456_789, :nsec)
      Dir[File.join(dir, "lib", "*.rb")].each { |path| File.utime(settled, settled, path) }
      File.utime(whole, whole, File.join(dir, "lib/other.rb"))
      hover(server, "made =")
      hashed = hashed_files

      hover(server, "made =")

      expect(hashed).to eq(["other.rb"])
    end

    it "forgets the record of a file that is no longer configured" do
      records = Rigor::LanguageServer::WorldWatch::Records.new
      paths = %w[lib/maker.rb lib/other.rb].map { |name| File.join(dir, name) }
      build_server
      Rigor::Cache::FileDigest.with_run { records.digests_at(paths) }
      Rigor::Cache::FileDigest.with_run { records.digests_at(paths.first(1)) }

      expect(records.instance_variable_get(:@records).keys).to eq(paths.first(1))
    end

    it "re-hashes a touched file once, then validates it by its stat again" do
      server = build_server
      hover(server, "made =")
      FileUtils.touch(File.join(dir, "lib/maker.rb"), mtime: Time.now - 30)
      builds = count_index_builds
      hashed = hashed_files

      2.times { hover(server, "made =") }

      expect(hashed).to eq(["maker.rb"])
      expect(builds.call).to eq(0)
    end

    # ADR-87's racy row: the pack's instant is the request's start, so a write that lands after the file was
    # digested leaves a pack the next request re-hashes.
    it "re-hashes, on the next request, a file written between its digest and its stat record" do
      server = build_server
      raced = false
      allow(Rigor::Cache::FileDigest).to receive(:stat_record).and_wrap_original do |original, path, digest|
        if !raced && File.basename(path) == "maker.rb"
          raced = true
          write("lib/maker.rb", "class Maker\n  def make = :s\nend\n")
        end
        original.call(path, digest)
      end
      hover(server, "made =")
      hashed = hashed_files

      hover(server, "made =")

      expect(raced).to be(true)
      expect(hashed.first).to eq("maker.rb")
      expect(answers(server)).to eq(cold_answers)
    end
  end

  describe "retention" do
    def slots(server) = server.project_context.instance_variable_get(:@positions)

    it "drops a document's slot when the document closes" do
      server = build_server
      hover(server, "made =")
      expect(slots(server).size).to eq(1)

      server.dispatch("textDocument/didClose", { textDocument: { uri: uri } })

      expect(slots(server).size).to eq(0)
    end

    it "drops a document's slot when a change supersedes its buffer" do
      server = build_server
      hover(server, "made =")

      change_document(server, "lib/main.rb", "#{main_source}\n", 2)

      expect(slots(server).size).to eq(0)
    end

    it "holds a slot for at most MAX_ENTRIES documents, the least recently used going first" do
      server = build_server
      names = Array.new(described_class::MAX_ENTRIES + 2) { |index| "lib/extra#{index}.rb" }
      names.each { |rel| open_document(server, rel, "x = 1\nx\n") }
      builds = count_index_builds

      names.each { |rel| hover_x(server, rel) }
      expect(builds.call).to eq(names.size)
      expect(slots(server).size).to eq(described_class::MAX_ENTRIES)

      # A hit makes its document the most recently used: the next eviction takes the one after it.
      hover_x(server, names[2])
      expect(builds.call).to eq(names.size)
      hover_x(server, names.first)
      expect(builds.call).to eq(names.size + 1)
      hover_x(server, names[2])
      expect(builds.call).to eq(names.size + 1)
      hover_x(server, names[3])
      expect(builds.call).to eq(names.size + 2)
    end

    it "drops, on the first request under a new world, every index built under another" do
      server = build_server
      open_document(server, "lib/extra.rb", "x = 1\nx\n")
      hover(server, "made =")
      hover_x(server, "lib/extra.rb")
      held = slots(server).instance_variable_get(:@slots)
      # Compared by class: a failure message that inspects a held index walks the whole environment.
      kept = -> { held.transform_values { |slot| [slot.position.class, slot.parse_result.class] } }
      index = Rigor::LanguageServer::PositionIndex
      expect(kept.call).to eq(uri => [index, Prism::ParseResult], uri_of("lib/extra.rb") => [index, Prism::ParseResult])

      server.dispatch("workspace/didChangeWatchedFiles", { changes: [] })
      hover_x(server, "lib/extra.rb")

      expect(kept.call).to eq(uri => [NilClass, Prism::ParseResult],
                              uri_of("lib/extra.rb") => [index, Prism::ParseResult])
    end

    # The cache belongs to the dispatch thread. A reset reaches the context on the save round's thread too, so it
    # only moves an epoch, and the dispatch thread's next entry into the cache drops the indexes.
    it "leaves the slots alone when the world is reset from another thread, and drops every index at the next entry" do
      server = build_server
      open_document(server, "lib/extra.rb", "x = 1\nx\n")
      hover(server, "made =")
      hover_x(server, "lib/extra.rb")
      context = server.project_context
      held = slots(server).instance_variable_get(:@slots)
      held.each_value { |slot| slot.reads[:row] = :held }
      state = lambda do
        held.values.map { |slot| [slot.position.class, slot.token.class, slot.reads, slot.parse_result.class] }
      end
      built = state.call
      watch = context.instance_variable_get(:@world_watch)

      Thread.new { context.send(:rebaseline) }.join

      expect(state.call).to eq(built)
      expect(built.map(&:first)).to eq([Rigor::LanguageServer::PositionIndex] * 2)
      expect(watch.instance_variable_get(:@token).nil?).to be(false)

      context.retain_positions(held.values.map(&:buffer))

      expect(state.call).to eq([[NilClass, NilClass, {}, Prism::ParseResult]] * 2)
      # Neither holder keeps the old environment alive through a token.
      expect(slots(server).instance_variable_get(:@world).nil?).to be(true)
      expect(watch.instance_variable_get(:@token).nil?).to be(true)
    end

    it "applies a reset at a parse, and rebuilds at the index lookup after one" do
      server = build_server
      hover(server, "made =")
      context = server.project_context
      slot = -> { slots(server).instance_variable_get(:@slots).fetch(uri) }
      entry = slot.call.buffer

      context.invalidate!
      context.parse_for(main_path, entry)
      expect(slot.call.position.nil?).to be(true)

      hover(server, "made =")
      context.invalidate!
      builds = count_index_builds
      hover(server, "made =")
      expect(builds.call).to eq(1)
    end

    it "drops the receipt of an index built under another world with it" do
      server = build_server
      open_document(server, "lib/extra.rb", "x = 1\nx\n")
      hover(server, "made =")
      held = slots(server).instance_variable_get(:@slots)
      held.fetch(uri).reads[:row] = :held
      allow(server.project_context).to receive(:world_token).and_return(Object.new)

      hover_x(server, "lib/extra.rb")

      expect([held.fetch(uri).position.class, held.fetch(uri).reads]).to eq([NilClass, {}])
    end

    # A fold that outlives a reset holds the bundles of the world before it.
    it "does not adopt a fold's bundles into a world that was reset while the fold ran" do
      context = Rigor::LanguageServer::ProjectContext.new(configuration: configuration)
      context.send(:discovery_bundles)
      allow(Rigor::Protection::DiscoverySeed).to receive(:fold_for_buffer).and_wrap_original do |original, **kwargs|
        original.call(**kwargs).tap { context.invalidate! }
      end

      context.seeded_scope_for(path: main_path, bytes: main_source)

      expect(context.instance_variable_get(:@discovery_bundles)).to be_nil
    end

    # ADR-134 WD7: the fold's refreshed bundles replace the context's, so a file saved once is re-walked once.
    it "adopts the bundle a fold refreshed, and keeps the on-disk bundle of the buffer's own file" do
      server = build_server
      bundles = -> { server.project_context.send(:discovery_bundles) }
      digests = -> { bundles.call.transform_values { |bundle| bundle[:digest] } }
      on_disk = digests.call
      hover(server, "made =")
      expect(digests.call).to eq(on_disk)

      write("lib/maker.rb", "class Maker\n  def make = 12\nend\n")
      change_document(server, "lib/main.rb", "#{main_source}\n", 2)
      hover(server, "made =")

      expect(digests.call.keys).to eq(on_disk.keys)
      moved = digests.call.reject { |path, digest| on_disk[path] == digest }
      expect(moved).to eq("lib/maker.rb" => Digest::SHA256.file(File.join(dir, "lib/maker.rb")).hexdigest)
      held = bundles.call
      hover(server, "made =", source: "#{main_source}\n")
      change_document(server, "lib/main.rb", main_source, 3)
      hover(server, "made =")
      expect(bundles.call.equal?(held)).to be(true)
    end
  end

  describe "the receipt's external rows" do
    let(:schema) { File.join(dir, "schema.txt") }
    let(:boundary) do
      policy = Rigor::Plugin::TrustPolicy.new(allowed_read_roots: [dir])
      Rigor::Plugin::IoBoundary.new(policy: policy, plugin_id: "demo")
    end

    before { File.write(schema, "v1") }

    # A cache whose build reads through `during_build`, and a lookup of one buffer under one token.
    def lookups(during_build: -> {})
      builds = 0
      fold_view = lambda do |**|
        builds += 1
        during_build.call
        Rigor::LanguageServer::ProjectContext::FoldView.new(
          scope: Rigor::Scope.empty(environment: Rigor::Environment.default), fold: nil
        )
      end
      cache = described_class.new(fold_view: fold_view)
      entry = Rigor::LanguageServer::BufferTable.new.open(uri: uri, bytes: "x = 1\n", version: 1)
      token = Object.new
      lookup = lambda do |&block|
        Rigor::Cache::FileDigest.with_run do
          cache.with_index(main_path, entry, target_ruby: nil, token: token, &block || ->(_) {})
        end
      end
      [lookup, -> { builds }, -> { cache.instance_variable_get(:@slots).fetch(uri) }]
    end

    it "rebuilds once a file a plugin read while the index was built has changed" do
      lookup, builds = lookups(during_build: -> { boundary.read_file(schema) })
      2.times { lookup.call }
      expect(builds.call).to eq(1)

      File.write(schema, "v2 and longer")
      lookup.call

      expect(builds.call).to eq(2)
    end

    it "rebuilds once a file a plugin read while a later request typed against the index has changed" do
      lookup, builds = lookups
      lookup.call
      lookup.call { |_position| boundary.read_file(schema) }
      lookup.call
      expect(builds.call).to eq(1)

      File.write(schema, "v2 and longer")
      lookup.call

      expect(builds.call).to eq(2)
    end

    # Every request is its own run, and a `:stat` row carries its run's recording instant: the rows of two requests
    # over an unmoved file differ. The receipt keeps one row per file, the earliest.
    it "holds one row for a file however many requests read it, and that row is the first" do
      lookup, builds, slot = lookups
      read = ->(_position) { Rigor::Plugin::IoBoundary.new(policy: boundary.policy, plugin_id: "demo").read_file(schema) }
      lookup.call(&read)
      first = slot.call.reads.values

      20.times { lookup.call(&read) }

      expect(slot.call.reads.size).to eq(1)
      expect(slot.call.reads.values.first.equal?(first.first)).to be(true)
      expect(builds.call).to eq(1)
    end

    # A probe's `:exists` row stays fresh when the file's bytes move; it must not stand in for the `:stat` row a
    # later read of the same path makes.
    it "keeps a content row beside an existence row of the same path" do
      lookup, builds = lookups
      lookup.call { |_position| boundary.file?(schema) }
      lookup.call { |_position| boundary.read_file(schema) }
      lookup.call
      expect(builds.call).to eq(1)

      File.write(schema, "v2 and longer")
      lookup.call

      expect(builds.call).to eq(2)
    end

    it "validates a row a later request added after the receipt was first checked" do
      other = File.join(dir, "other.txt")
      File.write(other, "o1")
      lookup, builds = lookups
      lookup.call { |_position| boundary.read_file(schema) }
      lookup.call
      lookup.call { |_position| boundary.read_file(other) }
      expect(builds.call).to eq(1)

      File.write(other, "o2 and longer")
      lookup.call

      expect(builds.call).to eq(2)
    end

    it "starts the receipt again with the index, so the request after a rebuild is a hit" do
      lookup, builds = lookups(during_build: -> { boundary.read_file(schema) })
      lookup.call
      File.write(schema, "v2 and longer")
      lookup.call
      expect(builds.call).to eq(2)

      lookup.call

      expect(builds.call).to eq(2)
    end
  end

  describe Rigor::LanguageServer::WorldToken do
    # Tokens are compared with `==` and `equal?` here, never by a matcher: a failure message that inspects a token
    # walks its environment and does not return.
    def context_for(config = configuration, loader: nil)
      Rigor::LanguageServer::ProjectContext.new(configuration: config, configuration_loader: loader)
    end

    it "is the same object across reads while nothing moved" do
      context = context_for

      expect(context.world_token.equal?(context.world_token)).to be(true)
    end

    it "takes its records inside a digest run when it is read outside a request scope" do
      in_run = []
      allow(Rigor::Cache::FileDigest).to receive(:stat_record).and_wrap_original do |original, *args|
        in_run << Rigor::Cache::FileDigest.run?
        original.call(*args)
      end

      context_for.world_token

      expect(in_run).to eq([true] * 4)
    end

    it "moves when a configured file's bytes move on disk, and names each file's digest" do
      context = context_for
      before = context.world_token

      write("lib/maker.rb", "class Maker\n  def make = 12\nend\n")
      after = context.world_token

      expect(after == before).to be(false)
      files = ->(token) { token.send(:files) }
      expect(files.call(after).keys).to eq(files.call(before).keys)
      moved = files.call(after).reject { |path, digest| files.call(before)[path] == digest }.keys
      expect(moved.map { |path| File.basename(path) }).to eq(["maker.rb"])
    end

    it "does not move when a file is rewritten with the bytes it had" do
      context = context_for
      before = context.world_token

      write("lib/maker.rb", File.binread(File.join(dir, "lib/maker.rb")))

      expect(context.world_token.equal?(before)).to be(true)
    end

    it "moves when the world is invalidated" do
      context = context_for
      before = context.world_token

      context.invalidate!

      expect(context.world_token == before).to be(false)
    end

    # The file is configured by name, so it stays listed while it is gone. One a configured directory lists leaves
    # the listing instead, and the world is rebuilt (#3634, `world_revalidation_spec.rb`).
    it "moves when a configured file stops being readable, and again when it returns" do
      context = context_for(configuration("paths" => %w[lib/maker.rb lib/lib.rb lib/other.rb lib/main.rb]))
      before = context.world_token
      body = File.binread(File.join(dir, "lib/other.rb"))

      FileUtils.rm(File.join(dir, "lib/other.rb"))
      gone = context.world_token
      write("lib/other.rb", body)

      expect(gone == before).to be(false)
      expect(gone.send(:files).values).to include(nil)
      expect(context.world_token == before).to be(true)
    end

    it "compares the environment and the project scan by identity, and the rest by content" do
      context = context_for
      token = context.world_token
      copy = ->(**changes) { described_class.new(**token_members(token), **changes) }
      listed = token.send(:files)

      expect(copy.call == token).to be(true)
      expect(copy.call.hash).to eq(token.hash)
      expect(copy.call(files: listed.dup) == token).to be(true)
      expect(copy.call(files: listed.to_a.reverse.to_h) == token).to be(false)
      expect(copy.call(files: listed.merge(listed.keys.first => "0")) == token).to be(false)
      expect(copy.call(configuration: [{}, "0"]) == token).to be(false)
      expect(copy.call(environment: Object.new) == token).to be(false)
      expect(copy.call(project_scan: Object.new) == token).to be(false)
    end

    def token_members(token)
      { environment: token.send(:environment), project_scan: token.send(:project_scan),
        configuration: token.send(:configuration), files: token.send(:files) }
    end

    # ADR-134 I8 — every field `reset_world` clears is in the world: the token moves when it is rebuilt, or no
    # position request reads it.
    it "covers every field ProjectContext#reset_world clears" do
      source = File.read(Rigor::LanguageServer::ProjectContext.instance_method(:invalidate!).source_location.first)
      reset = Prism.parse(source).value.then { |root| find_def(root, :reset_world) }
      cleared = []
      walk(reset) { |node| cleared << node.name.to_s.delete_prefix("@").to_sym if ivar_write?(node) }

      expect(cleared).not_to be_empty
      expect(Rigor::LanguageServer::ProjectContext::WORLD_FIELDS.keys).to match_array(cleared)
      members = %i[environment project_scan configuration files]
      expect(Rigor::LanguageServer::ProjectContext::WORLD_FIELDS.values.compact.uniq - members).to be_empty
    end

    def ivar_write?(node) = node.is_a?(Prism::InstanceVariableWriteNode)

    def walk(node, &)
      return unless node.is_a?(Prism::Node)

      yield node
      node.compact_child_nodes.each { |child| walk(child, &) }
    end

    def find_def(root, name)
      found = nil
      walk(root) { |node| found = node if node.is_a?(Prism::DefNode) && node.name == name }
      found
    end
  end
end
