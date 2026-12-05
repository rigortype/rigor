# frozen_string_literal: true

require "fileutils"
require "tmpdir"

require "rigor/language_server"
require "rigor/configuration"

# Issue #3493 — after a settings change the server did not send `workspace/inlayHint/refresh`, so a client that does
# not refresh on its own kept the hints of the old kinds until its next edit or scroll. The server now asks, once per
# move of the kinds in force (the editor's `inlayHints` merged with `.rigor.yml`'s `lsp.inlay_hints`), when the client
# advertised `workspace.inlayHint.refreshSupport`.
RSpec.describe Rigor::LanguageServer::InlayHintRefresh do
  let(:writer) do
    Class.new do
      attr_reader :payloads

      def initialize = @payloads = []
      def write(payload) = @payloads << payload
    end.new
  end

  let(:refresh_capability) { { workspace: { inlayHint: { refreshSupport: true } } } }

  def refreshes
    writer.payloads.select { |payload| payload[:method] == "workspace/inlayHint/refresh" }
  end

  def settings(kinds) = { settings: { rigor: { inlayHints: kinds } } }

  describe "on workspace/didChangeConfiguration" do
    # A project whose `.rigor.yml` switches `parameterNames` off; a context the server can invalidate.
    let(:project_context) do
      Struct.new(:configuration) do
        def invalidate! = nil
      end.new(Rigor::Configuration.new("paths" => [], "lsp" => { "inlay_hints" => { "parameter_names" => false } }))
    end
    let(:inlay_provider) { Object.new }
    let(:server) do
      Rigor::LanguageServer::Server.new(inlay_hint_provider: inlay_provider, project_context: project_context,
                                        writer: writer, log: ->(_) {})
    end

    def boot(capabilities: refresh_capability, kinds: { variableTypes: false })
      server.dispatch("initialize",
                      { capabilities: capabilities, initializationOptions: { rigor: { inlayHints: kinds } } })
    end

    it "asks the client to refresh when a pushed setting switches a kind on, and again when it switches it off" do
      boot

      server.dispatch("workspace/didChangeConfiguration", settings(variableTypes: true))
      server.dispatch("workspace/didChangeConfiguration", settings(variableTypes: false))

      expect(refreshes).to eq([{ id: "rigor-inlay-refresh-1", method: "workspace/inlayHint/refresh" },
                               { id: "rigor-inlay-refresh-2", method: "workspace/inlayHint/refresh" }])
    end

    it "sends nothing at initialize, nor for a push that leaves the kinds in force as they were" do
      boot

      server.dispatch("workspace/didChangeConfiguration", settings(variableTypes: false, notAKind: true))
      server.dispatch("workspace/didChangeConfiguration",
                      { settings: { rigor: { diagnostics: { minimumSeverity: "error" },
                                             inlayHints: { variableTypes: false } } } })

      expect(writer.payloads).to be_empty
    end

    # The kinds compared are the merged ones: the editor switching on a kind the project holds off changes nothing on
    # screen.
    it "sends nothing when the kind the editor switches on is one the project switches off" do
      boot(kinds: { variableTypes: false, parameterNames: false })

      server.dispatch("workspace/didChangeConfiguration", settings(variableTypes: false, parameterNames: true))

      expect(writer.payloads).to be_empty
    end

    it "sends nothing to a client that did not advertise refreshSupport" do
      boot(capabilities: { workspace: { inlayHint: { refreshSupport: false } } })

      server.dispatch("workspace/didChangeConfiguration", settings(variableTypes: true))

      expect(writer.payloads).to be_empty
    end

    it "sends nothing from a server that does not answer textDocument/inlayHint" do
      bare = Rigor::LanguageServer::Server.new(project_context: project_context, writer: writer, log: ->(_) {})
      bare.dispatch("initialize", { capabilities: refresh_capability,
                                    initializationOptions: { rigor: { inlayHints: { variableTypes: false } } } })

      bare.dispatch("workspace/didChangeConfiguration", settings(variableTypes: true))

      expect(writer.payloads).to be_empty
    end
  end

  # The wiring `rigor lsp` builds (`CLI::LspCommand#build_server`), minus the debouncer so a save round runs inline.
  describe "on a save round's configuration reload" do
    def with_project(config)
      Dir.mktmpdir("rigor-lsp-inlay-refresh-") do |dir|
        FileUtils.mkdir_p(File.join(dir, "lib"))
        File.write(File.join(dir, "lib", "a.rb"), "x = 1\n")
        File.write(File.join(dir, ".rigor.yml"), config)
        Dir.chdir(dir) { yield dir }
      end
    end

    def boot_server(dir, capabilities: refresh_capability)
      config_path = File.join(dir, ".rigor.yml")
      context = Rigor::LanguageServer::ProjectContext.new(
        configuration: Rigor::Configuration.load(config_path),
        configuration_loader: -> { Rigor::Configuration.load(config_path) }
      )
      buffer_table = Rigor::LanguageServer::BufferTable.new
      publisher = Rigor::LanguageServer::DiagnosticPublisher.new(
        writer: writer, buffer_table: buffer_table, project_context: context
      )
      server = Rigor::LanguageServer::Server.new(
        buffer_table: buffer_table, publisher: publisher, project_context: context, writer: writer,
        inlay_hint_provider: Rigor::LanguageServer::InlayHintProvider.new(buffer_table: buffer_table,
                                                                          project_context: context)
      )
      server.dispatch("initialize", { capabilities: capabilities,
                                      initializationOptions: { rigor: { inlayHints: { variableTypes: true } } } })
      [server, publisher]
    end

    it "asks the client to refresh when the reloaded `lsp.inlay_hints` switches a kind off" do
      with_project("paths:\n  - lib\n") do |dir|
        _server, publisher = boot_server(dir)
        File.write(File.join(dir, ".rigor.yml"), "paths:\n  - lib\nlsp:\n  inlay_hints:\n    variable_types: false\n")

        publisher.publish_project("file://#{File.join(dir, 'lib', 'a.rb')}")

        expect(refreshes).to eq([{ id: "rigor-inlay-refresh-1", method: "workspace/inlayHint/refresh" }])
      end
    end

    it "sends nothing on a save round that reloads the same switches" do
      with_project("paths:\n  - lib\nlsp:\n  inlay_hints:\n    variable_types: false\n") do |dir|
        _server, publisher = boot_server(dir)

        publisher.publish_project("file://#{File.join(dir, 'lib', 'a.rb')}")

        expect(refreshes).to be_empty
      end
    end

    it "sends nothing once the server is shut down" do
      with_project("paths:\n  - lib\n") do |dir|
        server, publisher = boot_server(dir)
        server.dispatch("shutdown", nil)
        File.write(File.join(dir, ".rigor.yml"), "paths:\n  - lib\nlsp:\n  inlay_hints:\n    variable_types: false\n")

        publisher.publish_project("file://#{File.join(dir, 'lib', 'a.rb')}")

        expect(refreshes).to be_empty
      end
    end
  end

  # Two threads note one move: the dispatch thread after a `didChangeConfiguration`, the save round's after its
  # reload. Whichever runs second sees the kinds the first recorded, so the client is asked once.
  it "sends one request for a move that two callers note" do
    refresh = described_class.new(writer: writer)
    refresh.start(supported: true) { Set["variableTypes"] }

    2.times { refresh.note { Set["variableTypes", "returnTypes"] } }

    expect(refreshes.size).to eq(1)
  end

  # A server built without a writer (`Server.new`'s default) has nowhere to send the request.
  it "sends nothing, and raises nothing, without a writer" do
    refresh = described_class.new(writer: nil)
    refresh.start(supported: true) { Set["variableTypes"] }

    expect { refresh.note { Set["returnTypes"] } }.not_to raise_error
  end
end
