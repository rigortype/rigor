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

    # Review of #3728: the refresh runs on the round's thread, so a writer that raises (the client's pipe closed) must
    # not take the round's diagnostics with it.
    it "publishes the round, and logs the error, when the refresh raises" do
      with_project("paths:\n  - lib\n") do |dir|
        server, publisher = boot_server(dir)
        uri = "file://#{File.join(dir, 'lib', 'a.rb')}"
        server.dispatch("textDocument/didOpen",
                        { textDocument: { uri: uri, languageId: "ruby", version: 1, text: "x = 1\n" } })
        writer.payloads.clear
        publisher.after_reload = -> { raise Errno::EPIPE }

        expect { publisher.publish_project(uri) }.to output(/after_reload raised Errno::EPIPE/).to_stderr
        expect(writer.payloads.filter_map { |payload| payload.dig(:params, :uri) }).to eq([uri])
      end
    end
  end

  # Review of #3728: the save round's thread computes the kinds while the dispatch thread answers `shutdown`. The
  # client stops listening at the shutdown response, so a refresh the round sends must go out before it or not at all.
  # A queue holds the round inside the kinds computation until the shutdown has either returned or is waiting on it.
  describe "a save round's refresh racing shutdown" do
    let(:held) { Thread::Queue.new }
    let(:entered) { Thread::Queue.new }
    let(:context) do
      Class.new do
        attr_writer :hold

        def initialize(configuration, held, entered)
          @configuration = configuration
          @held = held
          @entered = entered
          @hold = false
        end

        # The round reads the reloaded configuration here; while held, it waits for the spec to hand it over.
        def configuration
          return @configuration unless @hold

          @hold = false
          @entered << true
          @configuration = @held.pop
        end
      end.new(Rigor::Configuration.new("paths" => []), held, entered)
    end
    let(:publisher) { Struct.new(:after_reload) { def cancel_pending = nil }.new }
    let(:server) do
      Rigor::LanguageServer::Server.new(inlay_hint_provider: Object.new, project_context: context,
                                        publisher: publisher, writer: writer, log: ->(_) {})
    end

    it "sends nothing after the shutdown response" do
      server.dispatch("initialize", { capabilities: refresh_capability,
                                      initializationOptions: { rigor: { inlayHints: { variableTypes: true } } } })
      context.hold = true
      round = Thread.new { publisher.after_reload.call }
      entered.pop
      shutdown = Thread.new do
        server.dispatch("shutdown", nil)
        writer.write(id: 1, result: nil) # what the loop writes once `dispatch` returns
      end
      Thread.pass until [false, "sleep"].include?(shutdown.status)
      held << Rigor::Configuration.new("paths" => [], "lsp" => { "inlay_hints" => { "variable_types" => false } })
      [round, shutdown].each(&:join)

      written = writer.payloads.map { |payload| payload[:method] || :shutdown_response }
      expect(written.drop_while { |message| message != :shutdown_response }).to eq([:shutdown_response])
    end

    # The same race with the round held inside the refresh's write, after it decided to send.
    it "sends nothing after the shutdown response when the round is already writing the refresh" do
      server.dispatch("initialize", { capabilities: refresh_capability,
                                      initializationOptions: { rigor: { inlayHints: { variableTypes: true } } } })
      switched_off = { "paths" => [], "lsp" => { "inlay_hints" => { "variable_types" => false } } }
      context.instance_variable_set(:@configuration, Rigor::Configuration.new(switched_off))
      writing = Thread::Queue.new
      written_through = Thread::Queue.new
      writer.define_singleton_method(:write) do |payload|
        if payload[:method] == "workspace/inlayHint/refresh"
          writing << true
          written_through.pop
        end
        payloads << payload
      end
      round = Thread.new { publisher.after_reload.call }
      writing.pop
      shutdown = Thread.new do
        server.dispatch("shutdown", nil)
        writer.write(id: 1, result: nil)
      end
      Thread.pass until [false, "sleep"].include?(shutdown.status)
      written_through << true
      [round, shutdown].each(&:join)

      expect(writer.payloads.map { |payload| payload[:method] || :shutdown_response })
        .to eq(["workspace/inlayHint/refresh", :shutdown_response])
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
