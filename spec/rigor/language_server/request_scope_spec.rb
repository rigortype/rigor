# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "rigor/language_server"
require "rigor/configuration"

# Issue #3493 — every request that types a buffer runs inside a request scope: the `Cache::FileDigest` and
# `Inference::DefNodeResolver` run scopes `rigor check` types in, released when the request ends. Outside one,
# each resolution of a discovery handle re-parsed the handle's file (8,887 parses for one hover on parser's
# `builders/default.rb`, against 42 inside one).
RSpec.describe Rigor::LanguageServer::RequestScope do
  let(:dir) { File.realpath(Dir.mktmpdir("rigor-lsp-request-scope-")) }
  let(:main_path) { File.join(dir, "lib", "main.rb") }
  let(:uri) { "file://#{main_path}" }
  let(:all_hints) do
    { variableTypes: true, blockParameterTypes: true, returnTypes: true, parameterNames: true }
  end
  # `make` is defined in another file, `tick` only in RBS, and `from_mod` is synthesised by the plugin's trait.
  let(:main_source) do
    <<~RUBY
      class Main
        def run
          made = Maker.new.make
          ticked = Clock.new.tick
          traited = Widget.new.from_mod
          [made, ticked, traited]
        end
      end
    RUBY
  end

  around do |example|
    Dir.chdir(dir) { example.run }
  ensure
    Rigor::Plugin.unregister!
    FileUtils.rm_rf(dir)
  end

  before do
    write("lib/maker.rb", "class Maker\n  def make = \"s\"\nend\n")
    write("lib/widget.rb", "class Widget < TierBBase\n  traited :one\nend\n")
    write("lib/main.rb", main_source)
    write("sig/types.rbs", <<~RBS)
      class Clock
        def tick: () -> Integer
      end

      class TierBBase
      end

      module TierBMod
        def from_mod: () -> Symbol
      end
    RBS
    # The loader names a plugin by its class, so the class is a constant, defined once per process.
    write("rigor-lsp-trait-demo.rb", <<~RUBY)
      unless defined?(RigorLspRequestScopeTraitDemo)
        RigorLspRequestScopeTraitDemo = Class.new(Rigor::Plugin::Base) do
          manifest(
            id: "lsp-trait-demo", version: "0.1.0",
            trait_registries: [
              Rigor::Plugin::Macro::TraitRegistry.new(
                receiver_constraint: "TierBBase", method_name: :traited, symbol_arg_position: :rest,
                modules_by_symbol: { one: "TierBMod" }
              )
            ]
          )
        end
      end
      Rigor::Plugin.register(RigorLspRequestScopeTraitDemo)
    RUBY
  end

  def write(rel, text)
    path = File.join(dir, rel)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, text)
  end

  def configuration(extra = {})
    plugin = { "gem" => File.join(dir, "rigor-lsp-trait-demo.rb"), "id" => "lsp-trait-demo" }
    Rigor::Configuration.new({ "paths" => ["lib"], "signature_paths" => ["sig"], "plugins" => [plugin] }.merge(extra))
  end

  # A server wired as `rigor lsp` wires its typing providers, initialized for a client that applies versioned,
  # annotated edits, with every inlay-hint kind switched on and `lib/main.rb` open.
  def build_server(config = configuration)
    table = Rigor::LanguageServer::BufferTable.new
    context = Rigor::LanguageServer::ProjectContext.new(configuration: config)
    providers = %i[hover_provider inlay_hint_provider signature_help_provider completion_provider]
                .to_h { |key| [key, provider_class(key).new(buffer_table: table, project_context: context)] }
    server = Rigor::LanguageServer::Server.new(
      buffer_table: table, project_context: context, log: ->(_) {}, **providers,
      code_action_provider: Rigor::LanguageServer::CodeActionProvider.new(
        buffer_table: table, project_context: context, published_version: ->(_uri) { 1 }
      )
    )
    server.dispatch("initialize", { capabilities: { workspace: { workspaceEdit: {
                      documentChanges: true, changeAnnotationSupport: {}, resourceOperations: ["create"]
                    } } } })
    server.dispatch("initialized", {})
    server.dispatch("workspace/didChangeConfiguration", { settings: { rigor: { inlayHints: all_hints } } })
    server.dispatch("textDocument/didOpen",
                    { textDocument: { uri: uri, languageId: "ruby", version: 1, text: File.read(main_path) } })
    server
  end

  def provider_class(key)
    name = key.to_s.delete_suffix("_provider").split("_").map(&:capitalize).join
    Rigor::LanguageServer.const_get("#{name}Provider")
  end

  def position_of(needle, offset = 0)
    line = main_source.lines.index { |text| text.include?(needle) }
    { line: line, character: main_source.lines[line].index(needle) + offset }
  end

  # The type a hover shows: an expression's `type:` line, or the `# Type` / `# Return` section of a local's or an
  # RBS-declared call's hover.
  def hover_type(hover) = hover[:contents][:value][/^(?:type: +|# (?:Type|Return)\n)(.*)$/, 1]

  def hover_params(needle) = { textDocument: { uri: uri }, position: position_of(needle, 1) }

  def whole_file = { start: { line: 0, character: 0 }, end: { line: main_source.lines.size, character: 0 } }

  def code_action_params
    { textDocument: { uri: uri }, range: { start: position_of("def run"), end: position_of("def run") },
      context: { diagnostics: [], only: ["refactor"] } }
  end

  # Every request that types the buffer, as the editor sends it.
  def typed_requests
    {
      "textDocument/hover" => hover_params("make"),
      "textDocument/inlayHint" => { textDocument: { uri: uri }, range: whole_file },
      "textDocument/codeAction" => code_action_params,
      "textDocument/signatureHelp" => { textDocument: { uri: uri }, position: position_of("make", 4) },
      "textDocument/completion" => { textDocument: { uri: uri }, position: position_of(".make", 1) }
    }
  end

  # Records, per request, the discovery handles resolved and those resolved with no run scope installed.
  def spy_on_resolver
    seen = Hash.new { |hash, key| hash[key] = { handles: 0, unscoped: 0 } }
    current = nil
    allow(Rigor::Inference::DefNodeResolver).to receive(:resolve).and_wrap_original do |original, handle|
      if handle.is_a?(Rigor::Inference::DefHandle)
        seen[current][:handles] += 1
        seen[current][:unscoped] += 1 unless Rigor::Inference::DefNodeResolver.run_scope?
      end
      original.call(handle)
    end
    [seen, ->(label) { current = label }]
  end

  it "types every typing request inside a run scope, so no discovery handle is resolved outside one" do
    server = build_server
    seen, label = spy_on_resolver

    answers = typed_requests.to_h do |method, params|
      label.call(method)
      [method, server.dispatch(method, params)]
    end

    expect(answers.values).to all(satisfy { |answer| !(answer.is_a?(Hash) && answer.key?(:error)) })
    # Not vacuous: the hover types a call whose def lives in another file, read through its handle.
    expect(seen["textDocument/hover"][:handles]).to be_positive
    expect(seen.transform_values { |counts| counts[:unscoped] }).to all(satisfy { |_, count| count.zero? })
  end

  it "releases the scope and the thread's run-scoped slots when the request ends" do
    server = build_server
    Rigor::RunScopedSlots.release

    server.dispatch("textDocument/hover", hover_params("make"))

    expect(Rigor::Inference::DefNodeResolver.run_scope?).to be(false)
    expect(run_scoped_holding).to be_empty
  end

  # The three answers with no scope installed: each provider called directly, as before #3493.
  def unscoped_answers(server)
    {
      hovers: %w[.make .tick .from_mod].map do |needle|
        position = position_of(needle, 1)
        server.hover_provider.provide(uri: uri, line: position[:line], character: position[:character])
      end,
      hints: server.inlay_hint_provider.provide(
        uri: uri, range: whole_file,
        settings: Rigor::LanguageServer::EditorSettings.new(inlay_hints: all_hints.transform_keys(&:to_s))
      ),
      actions: server.code_action_provider.provide(
        uri: uri, context: code_action_params[:context], range: code_action_params[:range],
        signature_client: Rigor::LanguageServer::SignatureAction::Client.new(change_annotations: true,
                                                                             create_files: true)
      )
    }
  end

  # The same three, dispatched as the editor sends them.
  def scoped_answers(server)
    {
      hovers: %w[.make .tick .from_mod].map { |needle| server.dispatch("textDocument/hover", hover_params(needle)) },
      hints: server.dispatch("textDocument/inlayHint", typed_requests.fetch("textDocument/inlayHint")),
      actions: server.dispatch("textDocument/codeAction", code_action_params)
    }
  end

  # Labelled guard: this survives removing the scope. Where no handle's `Module.nesting` is rehydrated (no compact
  # `class A::B` def is reached, see the next example) the scope changes how often a file is parsed, not the answer.
  it "answers hover, inlay hints and the signature action as an unscoped request does where no nesting is rehydrated" do
    unscoped = unscoped_answers(build_server)
    Rigor::RunScopedSlots.release
    scoped = scoped_answers(build_server)

    expect(scoped).to eq(unscoped)
    # Each of the three sources answers a type, not `Dynamic`, so the comparison is not between two misses.
    expect(scoped[:hovers].map { |hover| hover_type(hover) }).to eq(['"s"', "Integer", "Symbol"])
    expect(scoped[:hints]).not_to be_empty
    expect(scoped[:actions].map { |action| action[:kind] }).to eq(["refactor.rewrite"])
  end

  # Labelled guard against a scope that outlives its request: with the two requests inside one held-open scope the
  # second answers the first's `"s"` from the resolver's memo of `maker.rb`'s first parse.
  it "reads a sibling file edited between two requests on the second one" do
    server = build_server
    first = server.dispatch("textDocument/hover", hover_params("make"))
    write("lib/maker.rb", "class Maker\n  def make = 1\nend\n")
    second = server.dispatch("textDocument/hover", hover_params("make"))

    expect([hover_type(first), hover_type(second)]).to eq(['"s"', "1"])
  end

  # Opens `rel` (written to disk first) as a second buffer and hovers the first occurrence of `needle` in it.
  def hover_in(server, rel, text, needle)
    write(rel, text)
    other = "file://#{File.join(dir, rel)}"
    server.dispatch("textDocument/didOpen",
                    { textDocument: { uri: other, languageId: "ruby", version: 1, text: text } })
    line = text.lines.index { |source| source.include?(needle) }
    server.dispatch("textDocument/hover", { textDocument: { uri: other },
                                            position: { line: line, character: text.lines[line].index(needle) + 1 } })
  end

  # The one place the scope changes an answer: inside it the resolver rehydrates the `Module.nesting` the bundle
  # recorded for a def, so a compact `class Outer::Flat` body does not see `Outer`'s constants, as Ruby does not
  # (`Inner` raises NameError there) and as `rigor type-of` answers. Unscoped, the peel fallback read `Inner` through
  # `Outer` and answered 3.
  it "answers what `rigor check` answers for a def in a compact-nested class, where the unscoped peel did not" do
    write("lib/outer.rb", "module Outer\n  LIMIT = 3\n  class Inner\n    def lim = LIMIT\n  end\nend\n")
    write("lib/flat.rb", "class Outer::Flat\n  def flat = Inner.new.lim\nend\n")
    source = "Outer::Flat.new.flat\n"
    server = build_server

    expect(hover_type(hover_in(server, "lib/use_flat.rb", source, ".flat"))).to eq("Dynamic[top]")
    position = { line: 0, character: source.index(".flat") + 1 }
    unscoped = server.hover_provider.provide(uri: "file://#{File.join(dir, 'lib/use_flat.rb')}", **position)
    expect(hover_type(unscoped)).to eq("3")
  end

  # The file-digest half of the scope: the seed re-walks a file whose bytes moved since its bundle was built, by its
  # digest. Without a digest run, or with one held across requests, the edit that adds `make2` is not seen.
  it "sees a method a sibling file gains between two requests" do
    server = build_server
    source = "Maker.new.make2\n"
    first = hover_in(server, "lib/use_make2.rb", source, ".make2")
    write("lib/maker.rb", "class Maker\n  def make = \"s\"\n  def make2 = 2\nend\n")
    position = { line: 0, character: source.index(".make2") + 1 }
    second = server.dispatch("textDocument/hover",
                             { textDocument: { uri: "file://#{File.join(dir, 'lib/use_make2.rb')}" },
                               position: position })

    expect([hover_type(first), hover_type(second)]).to eq(["Dynamic[top]", "2"])
  end

  # The digest run is also what carries the project's `cache.validation` into the request: `digest` makes every
  # freshness check re-hash, and only an installed run says so. The digest counts alone cannot pin the run here, since
  # a request hashes each of this fixture's files once with or without it.
  it "validates with the configuration's cache.validation mode inside the request" do
    server = build_server(configuration("cache" => { "validation" => "digest" }))
    strict = []
    allow(Rigor::Cache::FileDigest).to receive(:hexdigest).and_wrap_original do |original, path|
      strict << Rigor::Cache::FileDigest.strict_validation?
      original.call(path)
    end

    server.dispatch("textDocument/hover", hover_params("make"))

    expect(strict).not_to be_empty
    expect(strict).to all(be(true))
  end
end
