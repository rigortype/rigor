# frozen_string_literal: true

require "rigor/language_server"

RSpec.describe Rigor::LanguageServer::Server do
  let(:server) { described_class.new }

  describe "#dispatch — initialize → shutdown → exit happy path" do
    it "boots in :uninitialized and accepts `initialize`" do
      expect(server.state).to eq(:uninitialized)

      result = server.dispatch("initialize", { processId: 0, rootUri: nil, capabilities: {} })

      expect(server.state).to eq(:initialized)
      expect(result[:serverInfo]).to eq(name: "rigor-lsp", version: Rigor::VERSION)
      # textDocumentSync: INCREMENTAL (openClose + change: 2), with the position encoding stated explicitly.
      # `save` is advertised so the client sends didSave, which drives the whole-project publish round (#246);
      # `includeText: false` because the round reads the file the client just wrote.
      expect(result[:capabilities][:textDocumentSync])
        .to eq(openClose: true, change: 2, save: { includeText: false })
      expect(result[:capabilities][:positionEncoding]).to eq("utf-16")
    end

    it "accepts `shutdown` after `initialize` and transitions to :shutdown" do
      server.dispatch("initialize", {})
      result = server.dispatch("shutdown", nil)

      expect(server.state).to eq(:shutdown)
      expect(result).to be_nil
    end

    it "accepts `exit` after `shutdown` and sets exit_code = 0" do
      server.dispatch("initialize", {})
      server.dispatch("shutdown", nil)
      server.dispatch("exit", nil)

      expect(server).to be_exited
      expect(server.exit_code).to eq(0)
    end

    it "exits with code 1 if `exit` is called without a preceding `shutdown`" do
      # Per LSP § "exit": clients that exit without shutdown signal an abnormal termination; the server SHOULD set a
      # non-zero exit code.
      server.dispatch("initialize", {})
      server.dispatch("exit", nil)

      expect(server.exit_code).to eq(1)
    end
  end

  describe "params that are not the method's shape (#3521)" do
    it "answers InvalidParams for a member that is not an object, and logs the method" do
      logged = []
      server = described_class.new(log: ->(message) { logged << message })
      server.dispatch("initialize", {})

      result = server.dispatch("textDocument/didSave", { textDocument: "x" })

      expect(result.dig(:error, :code)).to eq(described_class::ERROR_INVALID_PARAMS)
      expect(logged).to eq(["textDocument/didSave: params: expected an object with `uri`"])
    end

    it "answers InvalidParams naming a missing member" do
      server = described_class.new(log: ->(_) {})
      server.dispatch("initialize", {})

      result = server.dispatch("textDocument/didChange", { textDocument: { uri: "file:///a.rb", version: 2 } })

      expect(result).to eq(error: { code: described_class::ERROR_INVALID_PARAMS,
                                    message: "params: expected an object with `contentChanges`" })
    end
  end

  # Issue #3521: a didChange the server cannot read leaves the held text behind the editor's, so it marks the URI
  # desynchronised; a later range edit must not splice into the stale text as if it were current.
  describe "a didChange the server cannot read" do
    let(:uri) { "file:///a.rb" }

    # Each publish the server asks for, so a change it could not read is seen to clear the document's diagnostics.
    let(:publishes) { [] }
    let(:publisher) do
      publishes = self.publishes
      Class.new do
        define_method(:publish_for) { |uri| publishes << uri }
        def announce_config_warnings(*) = nil
        def cancel_pending(*) = nil
      end.new
    end

    def after_change(params)
      table = Rigor::LanguageServer::BufferTable.new
      server = described_class.new(buffer_table: table, publisher: publisher, log: ->(_) {})
      server.dispatch("initialize", {})
      server.dispatch("textDocument/didOpen",
                      { textDocument: { uri: uri, languageId: "ruby", version: 1, text: "abc\n" } })
      publishes.clear
      result = server.dispatch("textDocument/didChange", params)
      [table[uri].bytes, table[uri].version, table.desynchronized?(uri), result&.dig(:error, :code)]
    end

    [nil, 5, true, {}].each do |changes|
      it "marks the buffer desynchronised for contentChanges #{changes.inspect}, keeping its text" do
        expect(after_change({ textDocument: { uri: uri, version: 2 }, contentChanges: changes }))
          .to eq(["abc\n", 1, true, nil])
      end
    end

    it "marks the buffer desynchronised, publishes it, and answers InvalidParams when contentChanges is missing" do
      expect(after_change({ textDocument: { uri: uri, version: 2 } }))
        .to eq(["abc\n", 1, true, described_class::ERROR_INVALID_PARAMS])
      expect(publishes).to eq([uri])
    end

    it "marks the buffer desynchronised and answers InvalidParams when the version is missing" do
      expect(after_change({ textDocument: { uri: uri }, contentChanges: [{ text: "new\n" }] }))
        .to eq(["abc\n", 1, true, described_class::ERROR_INVALID_PARAMS])
    end

    it "leaves the buffer as it is for an empty contentChanges" do
      expect(after_change({ textDocument: { uri: uri, version: 2 },
                            contentChanges: [] })).to eq(["abc\n", 1, false, nil])
      expect(publishes).to be_empty
    end
  end

  describe "state-violation errors" do
    it "returns ServerNotInitialized (-32002) for non-initialize methods before initialize" do
      result = server.dispatch("textDocument/hover", {})

      expect(result.dig(:error, :code)).to eq(Rigor::LanguageServer::Server::ERROR_SERVER_NOT_INITIALIZED)
      expect(result.dig(:error, :message)).to include("textDocument/hover")
    end

    it "returns InvalidRequest if `initialize` is called twice" do
      server.dispatch("initialize", {})
      result = server.dispatch("initialize", {})

      expect(result.dig(:error, :code)).to eq(Rigor::LanguageServer::Server::ERROR_INVALID_REQUEST)
    end

    it "rejects every method except `exit` after shutdown" do
      server.dispatch("initialize", {})
      server.dispatch("shutdown", nil)
      result = server.dispatch("textDocument/hover", {})

      expect(result.dig(:error, :code)).to eq(Rigor::LanguageServer::Server::ERROR_INVALID_REQUEST_AFTER_SHUTDOWN)
    end
  end

  describe "MethodNotFound for advertised-but-unwired methods" do
    it "responds with MethodNotFound (-32601) for slice-1's unknown methods" do
      server.dispatch("initialize", {})
      result = server.dispatch("textDocument/hover", {})

      # `Server.new` here has no hover_provider wired, so the dispatcher returns MethodNotFound even for
      # `textDocument/hover`.
      expect(result.dig(:error, :code)).to eq(Rigor::LanguageServer::Server::ERROR_METHOD_NOT_FOUND)
    end
  end

  describe "`initialized` notification" do
    it "is accepted as a no-op (returns nil)" do
      server.dispatch("initialize", {})

      expect(server.dispatch("initialized", {})).to be_nil
      expect(server.state).to eq(:initialized)
    end
  end

  describe "textDocument sync (slice 3)" do
    let(:uri) { "file:///abs/path/lib/foo.rb" }

    before { server.dispatch("initialize", {}) }

    def range_change(from_line, from_char, to_line, to_char, text)
      {
        range: {
          start: { line: from_line, character: from_char },
          end: { line: to_line, character: to_char }
        },
        text: text
      }
    end

    it "didOpen populates the BufferTable" do
      server.dispatch("textDocument/didOpen", {
                        textDocument: { uri: uri, languageId: "ruby", version: 1, text: "x = 1\n" }
                      })

      expect(server.buffer_table[uri].bytes).to eq("x = 1\n")
      expect(server.buffer_table[uri].version).to eq(1)
    end

    it "didChange with no range replaces the whole buffer (still legal under incremental sync)" do
      server.dispatch("textDocument/didOpen", {
                        textDocument: { uri: uri, languageId: "ruby", version: 1, text: "old\n" }
                      })
      server.dispatch("textDocument/didChange", {
                        textDocument: { uri: uri, version: 2 },
                        contentChanges: [{ text: "new\n" }]
                      })

      expect(server.buffer_table[uri].bytes).to eq("new\n")
      expect(server.buffer_table[uri].version).to eq(2)
    end

    it "didChange splices a range edit into the held buffer" do
      server.dispatch("textDocument/didOpen", {
                        textDocument: { uri: uri, languageId: "ruby", version: 1, text: "x = 1\ny = 2\n" }
                      })
      server.dispatch("textDocument/didChange", {
                        textDocument: { uri: uri, version: 2 },
                        contentChanges: [range_change(0, 4, 0, 5, "42")]
                      })

      expect(server.buffer_table[uri].bytes).to eq("x = 42\ny = 2\n")
      expect(server.buffer_table[uri].version).to eq(2)
    end

    it "didChange applies several range edits in order" do
      server.dispatch("textDocument/didOpen", {
                        textDocument: { uri: uri, languageId: "ruby", version: 1, text: "x\n" }
                      })
      server.dispatch("textDocument/didChange", {
                        textDocument: { uri: uri, version: 2 },
                        contentChanges: [range_change(0, 1, 0, 1, "yz"), range_change(0, 3, 0, 3, " = 1")]
                      })

      expect(server.buffer_table[uri].bytes).to eq("xyz = 1\n")
    end

    it "didChange counts a non-BMP character as two UTF-16 code units" do
      server.dispatch("textDocument/didOpen", {
                        textDocument: { uri: uri, languageId: "ruby", version: 1, text: %(a = "🍣"\n) }
                      })
      server.dispatch("textDocument/didChange", {
                        textDocument: { uri: uri, version: 2 },
                        contentChanges: [range_change(0, 8, 0, 8, ".freeze")]
                      })

      expect(server.buffer_table[uri].bytes).to eq(%(a = "🍣".freeze\n))
    end

    it "didChange with an unappliable range keeps the buffer and flags it desynchronised" do
      server.dispatch("textDocument/didOpen", {
                        textDocument: { uri: uri, languageId: "ruby", version: 1, text: "x = 1\n" }
                      })
      server.dispatch("textDocument/didChange", {
                        textDocument: { uri: uri, version: 2 },
                        contentChanges: [{ range: { start: { line: 0 }, end: { line: 0, character: 0 } }, text: "!" }]
                      })

      expect(server.buffer_table[uri].bytes).to eq("x = 1\n")
      expect(server.buffer_table.desynchronized?(uri)).to be(true)
    end

    it "didClose drops the entry from the BufferTable" do
      server.dispatch("textDocument/didOpen", {
                        textDocument: { uri: uri, languageId: "ruby", version: 1, text: "x" }
                      })
      server.dispatch("textDocument/didClose", { textDocument: { uri: uri } })

      expect(server.buffer_table[uri]).to be_nil
    end

    it "all three are notifications — dispatch returns nil" do
      open_result = server.dispatch("textDocument/didOpen", {
                                      textDocument: { uri: uri, languageId: "ruby", version: 1, text: "x" }
                                    })
      change_result = server.dispatch("textDocument/didChange", {
                                        textDocument: { uri: uri, version: 2 },
                                        contentChanges: [{ text: "y" }]
                                      })
      close_result = server.dispatch("textDocument/didClose", { textDocument: { uri: uri } })

      expect([open_result, change_result, close_result]).to all(be_nil)
    end
  end

  describe "publisher integration (slice 4)" do
    let(:uri) { "file:///abs/path/lib/foo.rb" }
    let(:publisher) do
      Class.new do
        attr_reader :publish_calls, :empty_calls

        def initialize
          @publish_calls = []
          @empty_calls = []
        end

        def publish_for(uri)
          @publish_calls << uri
        end

        def publish_empty(uri)
          @empty_calls << uri
        end
      end.new
    end
    let(:server) { described_class.new(publisher: publisher) }

    before { server.dispatch("initialize", {}) }

    it "calls publish_for after didOpen" do
      server.dispatch("textDocument/didOpen", {
                        textDocument: { uri: uri, languageId: "ruby", version: 1, text: "x" }
                      })

      expect(publisher.publish_calls).to eq([uri])
    end

    it "calls publish_for after didChange" do
      server.dispatch("textDocument/didOpen", {
                        textDocument: { uri: uri, languageId: "ruby", version: 1, text: "x" }
                      })
      server.dispatch("textDocument/didChange", {
                        textDocument: { uri: uri, version: 2 },
                        contentChanges: [{ text: "y" }]
                      })

      expect(publisher.publish_calls).to eq([uri, uri])
    end

    it "calls publish_empty after didClose to clear inline markers" do
      server.dispatch("textDocument/didOpen", {
                        textDocument: { uri: uri, languageId: "ruby", version: 1, text: "x" }
                      })
      server.dispatch("textDocument/didClose", { textDocument: { uri: uri } })

      expect(publisher.empty_calls).to eq([uri])
    end
  end

  describe "hover provider integration (slice 5)" do
    let(:uri) { "file:///abs/path/foo.rb" }

    context "when no hover provider is wired" do
      let(:server) { described_class.new }

      before { server.dispatch("initialize", {}) }

      it "advertises no hoverProvider capability" do
        server.dispatch("initialize", {})
        # `initialize` already ran in before; dispatching again is an invalid-request, so re-construct.
        s = described_class.new
        result = s.dispatch("initialize", {})
        expect(result[:capabilities]).not_to include(:hoverProvider)
      end

      it "returns MethodNotFound for textDocument/hover" do
        result = server.dispatch("textDocument/hover", {
                                   textDocument: { uri: uri },
                                   position: { line: 0, character: 0 }
                                 })

        expect(result.dig(:error, :code)).to eq(Rigor::LanguageServer::Server::ERROR_METHOD_NOT_FOUND)
      end
    end

    context "when a hover provider is wired" do
      let(:provider) do
        Class.new do
          def provide(uri:, line:, character:)
            { contents: { kind: "markdown", value: "<<#{uri}:#{line}:#{character}>>" } }
          end
        end.new
      end
      let(:server) { described_class.new(hover_provider: provider) }

      before { server.dispatch("initialize", {}) }

      it "advertises hoverProvider in capabilities" do
        s = described_class.new(hover_provider: provider)
        result = s.dispatch("initialize", {})
        expect(result[:capabilities][:hoverProvider]).to be(true)
      end

      it "routes textDocument/hover through the provider" do
        result = server.dispatch("textDocument/hover", {
                                   textDocument: { uri: uri },
                                   position: { line: 3, character: 7 }
                                 })

        expect(result[:contents][:value]).to eq("<<#{uri}:3:7>>")
      end
    end
  end

  describe "workspace/* invalidation (slice 7)" do
    let(:context) do
      Rigor::LanguageServer::ProjectContext.new(
        configuration: Rigor::Configuration.new("paths" => [])
      )
    end
    let(:server) { described_class.new(project_context: context) }

    before { server.dispatch("initialize", {}) }

    it "didChangeWatchedFiles bumps the project context generation" do
      expect do
        server.dispatch("workspace/didChangeWatchedFiles", { changes: [] })
      end.to change(context, :generation).by(1)
    end

    it "didChangeConfiguration bumps the project context generation" do
      expect do
        server.dispatch("workspace/didChangeConfiguration", { settings: {} })
      end.to change(context, :generation).by(1)
    end

    it "both are notifications — dispatch returns nil" do
      expect(server.dispatch("workspace/didChangeWatchedFiles", { changes: [] })).to be_nil
      expect(server.dispatch("workspace/didChangeConfiguration", { settings: {} })).to be_nil
    end

    # ADR-124 — the open buffers' markers were computed against the world the invalidation dropped.
    it "re-publishes the open buffers after either one" do
      publisher = instance_double(Rigor::LanguageServer::DiagnosticPublisher, republish_open: nil)
      server = described_class.new(project_context: context, publisher: publisher)
      server.dispatch("initialize", {})

      server.dispatch("workspace/didChangeWatchedFiles", { changes: [] })
      server.dispatch("workspace/didChangeConfiguration", { settings: {} })

      expect(publisher).to have_received(:republish_open).twice
    end
  end

  # Issue #2726 — editor-presentation settings arrive in `initializationOptions` and `didChangeConfiguration`.
  describe "editor settings" do
    let(:context) do
      Rigor::LanguageServer::ProjectContext.new(configuration: Rigor::Configuration.new("paths" => []))
    end
    let(:logged) { [] }
    let(:writer) do
      Class.new do
        attr_reader :payloads

        def initialize = @payloads = []
        def write(payload) = @payloads << payload
      end.new
    end
    let(:table) { Rigor::LanguageServer::BufferTable.new }
    let(:publisher) do
      Rigor::LanguageServer::DiagnosticPublisher.new(writer: writer, buffer_table: table, project_context: context)
    end
    let(:server) do
      described_class.new(buffer_table: table, publisher: publisher, project_context: context,
                          log: ->(message) { logged << message })
    end
    # What the VS Code extension sends (`editors/vscode/src/editorSettings.ts`).
    let(:vscode_section) { { rigor: { diagnostics: { minimumSeverity: "error" }, inlayHints: {} } } }

    def published_severities = writer.payloads.last.dig(:params, :diagnostics).map { |d| d[:severity] }

    it "applies the initializationOptions section before the first publish" do
      server.dispatch("initialize", { initializationOptions: vscode_section })

      publisher.send(:notify, "file:///a.rb", [{ severity: 1 }, { severity: 2 }])
      expect(server.editor_settings.minimum_severity).to eq("error")
      expect(published_severities).to eq([1])
    end

    it "keeps the defaults when initialize carries no initializationOptions" do
      described_class.new(log: ->(message) { logged << message }).dispatch("initialize", nil)
      server.dispatch("initialize", {})

      expect([server.editor_settings.minimum_severity, server.editor_settings.inlay_hints]).to eq(["hint", {}])
      expect(logged).to be_empty
    end

    it "replaces the settings on didChangeConfiguration and re-publishes the open buffers with them" do
      server.dispatch("initialize", {})
      Dir.mktmpdir("rigor-lsp-settings-") do |tmpdir|
        uri = "file://#{File.join(tmpdir, 'foo.rb')}"
        table.open(uri: uri, bytes: "def broken\n", version: 1)

        Dir.chdir(tmpdir) do
          server.dispatch("workspace/didChangeConfiguration", { settings: vscode_section })
        end

        expect(writer.payloads.map { |p| p.dig(:params, :uri) }).to eq([uri])
        expect(published_severities).to all(eq(1))
      end
      expect(server.editor_settings.minimum_severity).to eq("error")

      server.dispatch("workspace/didChangeConfiguration", { settings: { rigor: {} } })
      expect(server.editor_settings.minimum_severity).to eq("hint")
    end

    it "leaves the settings as they are on `settings: null`" do
      server.dispatch("initialize", { initializationOptions: vscode_section })
      server.dispatch("workspace/didChangeConfiguration", { settings: nil })

      expect(server.editor_settings.minimum_severity).to eq("error")
    end

    it "logs an ignored key and still answers with no error" do
      server.dispatch("initialize", {})
      result = server.dispatch("workspace/didChangeConfiguration", { settings: { rigor: { paths: [] } } })

      expect(result).to be_nil
      expect(logged).to eq(["ignoring unknown editor setting `paths`"])
    end

    it "logs a non-object settings payload instead of failing, keeping the current settings" do
      server.dispatch("initialize", { initializationOptions: vscode_section })
      expect(server.dispatch("workspace/didChangeConfiguration", { settings: "error" })).to be_nil
      expect(logged.size).to eq(1)
      expect(server.editor_settings.minimum_severity).to eq("error")
    end

    it "keeps the current severity when a pushed one is invalid" do
      server.dispatch("initialize", { initializationOptions: vscode_section })
      invalid = { rigor: { diagnostics: { minimumSeverity: "x" } } }
      server.dispatch("workspace/didChangeConfiguration", { settings: invalid })

      expect(server.editor_settings.minimum_severity).to eq("error")
    end

    it "does not apply a didChangeConfiguration that arrives before initialize" do
      result = server.dispatch("workspace/didChangeConfiguration", { settings: vscode_section })

      expect(result.dig(:error, :code)).to eq(described_class::ERROR_SERVER_NOT_INITIALIZED)
      expect(server.editor_settings).to equal(Rigor::LanguageServer::EditorSettings::DEFAULT)
    end

    it "keeps the settings out of the analysis configuration" do
      before = context.configuration
      server.dispatch("initialize", { initializationOptions: vscode_section })

      expect(context.configuration).to equal(before)
    end
  end

  # Issue #2727 — `textDocument/inlayHint`, with the kinds in force merged from the editor's settings and the project's
  # `lsp.inlay_hints` switches.
  describe "inlay hints" do
    let(:project_context) do
      Struct.new(:configuration) do
        def invalidate! = nil
      end.new(Rigor::Configuration.new("paths" => [], "lsp" => { "inlay_hints" => { "variable_types" => false } }))
    end
    let(:provider) do
      Class.new do
        attr_reader :calls

        def initialize = @calls = []

        def provide(**args)
          @calls << args
          []
        end
      end.new
    end
    let(:server) do
      described_class.new(inlay_hint_provider: provider, project_context: project_context, log: ->(_) {})
    end
    let(:range) { { start: { line: 0, character: 0 }, end: { line: 9, character: 0 } } }

    def request_kinds
      server.dispatch("textDocument/inlayHint", { textDocument: { uri: "file:///a.rb" }, range: range })
      provider.calls.last.fetch(:settings).inlay_hints
    end

    it "advertises the capability and routes the request with its range" do
      result = server.dispatch("initialize", {})
      server.dispatch("textDocument/inlayHint", { textDocument: { uri: "file:///a.rb" }, range: range })

      expect(result.dig(:capabilities, :inlayHintProvider)).to be(true)
      expect(provider.calls.last.slice(:uri, :range)).to eq(uri: "file:///a.rb", range: range)
    end

    it "lets the project's switch win over the editor's" do
      server.dispatch("initialize", { initializationOptions: { rigor: { inlayHints: { variableTypes: true } } } })

      expect(request_kinds).to eq("variableTypes" => false)
    end

    # An ignored value keeps the editor's own previous input, not the merged settings: once the project stops switching
    # the kind off, the editor's `true` is back.
    it "keeps the editor's input, not the merged value, where a pushed value is ignored" do
      server.dispatch("initialize", { initializationOptions: { rigor: { inlayHints: { variableTypes: true } } } })
      invalid = { rigor: { inlayHints: { variableTypes: "on" } } }
      server.dispatch("workspace/didChangeConfiguration", { settings: invalid })
      project_context.configuration = Rigor::Configuration.new("paths" => [])

      expect(request_kinds).to eq("variableTypes" => true)
    end
  end

  # Issue #2728 — code actions and the command they run.
  describe "code actions" do
    let(:writer) do
      Class.new do
        attr_reader :payloads

        def initialize = @payloads = []
        def write(payload) = @payloads << payload
      end.new
    end
    let(:provider) do
      Class.new do
        attr_reader :calls

        def initialize = @calls = []

        def provide(**args)
          @calls << args
          []
        end
      end.new
    end
    let(:server) { described_class.new(code_action_provider: provider, writer: writer) }
    let(:command) { Rigor::LanguageServer::CodeActionProvider::OPEN_DOCUMENTATION_COMMAND }
    let(:url) { Rigor::Analysis::RuleCatalog.documentation_url("call.undefined-method") }

    def code_action(context = { diagnostics: [] })
      server.dispatch("textDocument/codeAction", { textDocument: { uri: "file:///a.rb" }, context: context,
                                                   range: { start: { line: 0, character: 0 },
                                                            end: { line: 0, character: 0 } } })
      provider.calls.last
    end

    it "advertises quick fixes, the signature rewrite and the server's one command" do
      caps = server.dispatch("initialize", {})[:capabilities]

      expect(caps[:codeActionProvider]).to eq(codeActionKinds: %w[quickfix refactor.rewrite])
      expect(caps[:executeCommandProvider]).to eq(commands: [command])
    end

    it "advertises neither, and answers MethodNotFound, without a provider" do
      bare = described_class.new
      caps = bare.dispatch("initialize", {})[:capabilities]

      expect(caps).not_to include(:codeActionProvider, :executeCommandProvider)
      expect(bare.dispatch("workspace/executeCommand", { command: command }).dig(:error, :code))
        .to eq(described_class::ERROR_METHOD_NOT_FOUND)
    end

    it "asks for versioned edits only from a client that applies documentChanges" do
      server.dispatch("initialize", { capabilities: { workspace: { workspaceEdit: { documentChanges: true } } } })
      expect(code_action).to include(uri: "file:///a.rb", versioned_edits: true)

      plain = described_class.new(code_action_provider: provider, writer: writer)
      plain.dispatch("initialize", { capabilities: {} })
      plain.dispatch("textDocument/codeAction", { textDocument: { uri: "file:///a.rb" }, context: {} })
      expect(provider.calls.last).to include(versioned_edits: false)
    end

    it "hands the provider the range, and the change-annotation and file-creation support the signature edit needs" do
      server.dispatch("initialize", { capabilities: { workspace: { workspaceEdit: {
                        documentChanges: true, changeAnnotationSupport: {}, resourceOperations: %w[create rename]
                      } } } })
      expect(code_action).to include(
        range: { start: { line: 0, character: 0 }, end: { line: 0, character: 0 } },
        signature_client: Rigor::LanguageServer::SignatureAction::Client.new(change_annotations: true,
                                                                             create_files: true)
      )

      plain = described_class.new(code_action_provider: provider, writer: writer)
      plain.dispatch("initialize", { capabilities: { workspace: { workspaceEdit: { documentChanges: true } } } })
      plain.dispatch("textDocument/codeAction", { textDocument: { uri: "file:///a.rb" }, context: {} })
      expect(provider.calls.last).to include(
        range: nil,
        signature_client: Rigor::LanguageServer::SignatureAction::Client.new(change_annotations: false,
                                                                             create_files: false)
      )
    end

    it "opens the documentation through window/showDocument when the client supports it" do
      server.dispatch("initialize", { capabilities: { window: { showDocument: { support: true } } } })
      result = server.dispatch("workspace/executeCommand", { command: command, arguments: ["call.undefined-method"] })

      expect(result).to be_nil
      expect(writer.payloads).to eq([{ id: "rigor-1", method: "window/showDocument",
                                       params: { uri: url, external: true } }])
    end

    it "names the URL in a window/showMessage otherwise" do
      server.dispatch("initialize", {})
      server.dispatch("workspace/executeCommand", { command: command, arguments: ["call.undefined-method"] })

      expect(writer.payloads).to eq([{ method: "window/showMessage",
                                       params: { type: 3,
                                                 message: "Rigor documentation for call.undefined-method: #{url}" } }])
    end

    it "refuses an unknown command, and a rule with no documentation, with InvalidParams" do
      server.dispatch("initialize", {})

      [{ command: "rigor.other", arguments: ["call.undefined-method"] },
       { command: command, arguments: ["plugin.rails.unknown-column"] },
       { command: command }].each do |params|
        expect(server.dispatch("workspace/executeCommand", params).dig(:error, :code))
          .to eq(described_class::ERROR_INVALID_PARAMS)
      end
      expect(writer.payloads).to be_empty
    end
  end

  # Issue #1700 — every buffer event hands the open Ruby buffers to the project context, which rebuilds its
  # environment when they change the required-feature set the vendored `prime` signatures are gated on.
  describe "buffer events and the project context" do
    let(:context) { instance_double(Rigor::LanguageServer::ProjectContext, note_buffers: nil, configuration: nil) }
    let(:server) { described_class.new(project_context: context) }
    let(:uri) { "file:///tmp/rigor-lsp/a.rb" }

    before { server.dispatch("initialize", {}) }

    it "passes the open buffers on open, change, save and close" do
      server.dispatch("textDocument/didOpen",
                      { textDocument: { uri: uri, languageId: "ruby", version: 1, text: "p 1\n" } })
      server.dispatch("textDocument/didChange",
                      { textDocument: { uri: uri, version: 2 }, contentChanges: [{ text: "require 'prime'\n" }] })
      server.dispatch("textDocument/didSave", { textDocument: { uri: uri } })
      server.dispatch("textDocument/didClose", { textDocument: { uri: uri } })

      expect(context).to have_received(:note_buffers).with("/tmp/rigor-lsp/a.rb" => "p 1\n").ordered
      expect(context).to have_received(:note_buffers).with("/tmp/rigor-lsp/a.rb" => "require 'prime'\n").twice.ordered
      expect(context).to have_received(:note_buffers).with({}).ordered
    end
  end

  # #246 — didSave marks the buffer clean and starts the whole-project publish round.

  describe "textDocument/didSave" do
    let(:publisher) do
      Class.new do
        attr_reader :project_rounds, :buffer_publishes

        def initialize
          @project_rounds = []
          @buffer_publishes = []
        end

        def publish_for(uri) = @buffer_publishes << uri
        def publish_project(uri) = @project_rounds << uri
        def publish_empty(_uri) = nil
        def cancel_pending = nil
      end.new
    end

    it "clears the buffer's dirty mark and starts one project round for the saved URI" do
      table = Rigor::LanguageServer::BufferTable.new
      server = described_class.new(buffer_table: table, publisher: publisher)
      server.dispatch("initialize", { processId: 0, rootUri: nil, capabilities: {} })
      server.dispatch("textDocument/didOpen", {
                        textDocument: { uri: "file:///a.rb", languageId: "ruby", version: 1, text: "x = 1\n" }
                      })
      server.dispatch("textDocument/didChange", {
                        textDocument: { uri: "file:///a.rb", version: 2 },
                        contentChanges: [{ text: "x = 2\n" }]
                      })
      expect(table.dirty?("file:///a.rb")).to be(true)

      server.dispatch("textDocument/didSave", { textDocument: { uri: "file:///a.rb" } })

      expect(table.dirty?("file:///a.rb")).to be(false)
      expect(publisher.project_rounds).to eq(["file:///a.rb"])
      # didChange's own publish path is untouched — the save round must not change the keystroke budget.
      expect(publisher.buffer_publishes).to eq(["file:///a.rb", "file:///a.rb"])
    end
  end

  # Issue #3561 — textDocument/definition.
  describe "textDocument/definition" do
    let(:provider) do
      Class.new do
        attr_reader :calls

        def initialize = @calls = []

        def provide(**args)
          @calls << args.merge(scoped: Rigor::Inference::DefNodeResolver.run_scope?)
          []
        end
      end.new
    end
    let(:params) { { textDocument: { uri: "file:///a.rb" }, position: { line: 1, character: 2 } } }

    it "advertises definitionProvider and routes the position inside a request scope" do
      server = described_class.new(definition_provider: provider)

      expect(server.dispatch("initialize", { capabilities: {} }).dig(:capabilities, :definitionProvider)).to be(true)
      expect(server.dispatch("textDocument/definition", params)).to eq([])
      expect(provider.calls).to eq(
        [{ uri: "file:///a.rb", line: 1, character: 2, link_support: false, scoped: true }]
      )
    end

    it "asks for LocationLinks from a client that declares linkSupport" do
      server = described_class.new(definition_provider: provider)
      server.dispatch("initialize", { capabilities: { textDocument: { definition: { linkSupport: true } } } })
      server.dispatch("textDocument/definition", params)

      expect(provider.calls.last).to include(link_support: true)
    end

    it "advertises nothing, and answers MethodNotFound, without a provider" do
      bare = described_class.new

      expect(bare.dispatch("initialize", {})[:capabilities]).not_to include(:definitionProvider)
      expect(bare.dispatch("textDocument/definition", params).dig(:error, :code))
        .to eq(described_class::ERROR_METHOD_NOT_FOUND)
    end
  end

  # Issue #3567 — textDocument/references.
  describe "textDocument/references" do
    let(:provider) do
      Class.new do
        attr_reader :calls

        def initialize = @calls = []

        def provide(notify:, **args)
          @calls << args.merge(scoped: Rigor::Inference::DefNodeResolver.run_scope?)
          notify.call("window/showMessage", { type: 3, message: "partial" })
          []
        end
      end.new
    end
    let(:params) do
      { textDocument: { uri: "file:///a.rb" }, position: { line: 1, character: 2 },
        context: { includeDeclaration: true } }
    end

    it "advertises referencesProvider and routes the position and includeDeclaration inside a request scope" do
      written = []
      writer = Struct.new(:written) { def write(message) = written << message }.new(written)
      server = described_class.new(references_provider: provider, writer: writer)

      expect(server.dispatch("initialize", { capabilities: {} }).dig(:capabilities, :referencesProvider)).to be(true)
      expect(server.dispatch("textDocument/references", params)).to eq([])
      expect(provider.calls).to eq(
        [{ uri: "file:///a.rb", line: 1, character: 2, include_declaration: true, scoped: true }]
      )
      expect(written).to eq([{ method: "window/showMessage", params: { type: 3, message: "partial" } }])
    end

    it "advertises nothing, and answers MethodNotFound, without a provider" do
      bare = described_class.new

      expect(bare.dispatch("initialize", {})[:capabilities]).not_to include(:referencesProvider)
      expect(bare.dispatch("textDocument/references", params).dig(:error, :code))
        .to eq(described_class::ERROR_METHOD_NOT_FOUND)
    end
  end

  # Issue #3565 — textDocument/prepareRename and textDocument/rename.
  describe "textDocument/rename" do
    let(:provider) do
      Class.new do
        attr_reader :calls

        def initialize = @calls = []

        def prepare(**args)
          @calls << [:prepare, args]
          nil
        end

        def rename(**args)
          @calls << [:rename, args]
          nil
        end
      end.new
    end
    let(:params) { { textDocument: { uri: "file:///a.rb" }, position: { line: 1, character: 2 } } }
    let(:versioned) { { workspace: { workspaceEdit: { documentChanges: true } } } }

    it "advertises renameProvider as a boolean to a client without prepareSupport" do
      server = described_class.new(rename_provider: provider)

      expect(server.dispatch("initialize", { capabilities: {} }).dig(:capabilities, :renameProvider)).to be(true)
    end

    it "advertises prepareProvider to a client that declares prepareSupport" do
      server = described_class.new(rename_provider: provider)
      capabilities = { textDocument: { rename: { prepareSupport: true } } }

      expect(server.dispatch("initialize", { capabilities: capabilities }).dig(:capabilities, :renameProvider))
        .to eq(prepareProvider: true)
    end

    it "routes both requests with the position, the new name and whether the client applies documentChanges" do
      server = described_class.new(rename_provider: provider)
      server.dispatch("initialize", { capabilities: versioned })
      server.dispatch("textDocument/prepareRename", params)
      server.dispatch("textDocument/rename", params.merge(newName: "total"))

      expect(provider.calls).to eq(
        [[:prepare, { uri: "file:///a.rb", line: 1, character: 2, versioned_edits: true }],
         [:rename, { uri: "file:///a.rb", line: 1, character: 2, new_name: "total", versioned_edits: true }]]
      )
    end

    it "tells the provider when the client does not apply documentChanges" do
      server = described_class.new(rename_provider: provider)
      server.dispatch("initialize", { capabilities: {} })
      server.dispatch("textDocument/rename", params.merge(newName: "total"))

      expect(provider.calls.last.last).to include(versioned_edits: false)
    end

    it "advertises nothing, and answers MethodNotFound, without a provider" do
      bare = described_class.new

      expect(bare.dispatch("initialize", {})[:capabilities]).not_to include(:renameProvider)
      %w[textDocument/prepareRename textDocument/rename].each do |method|
        expect(bare.dispatch(method, params.merge(newName: "x")).dig(:error, :code))
          .to eq(described_class::ERROR_METHOD_NOT_FOUND)
      end
    end
  end
end
