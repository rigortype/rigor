# frozen_string_literal: true

require_relative "../version"
require_relative "buffer_table"
require_relative "code_action_provider"
require_relative "request_scope"
require_relative "editor_settings"
require_relative "inlay_hint_provider"
require_relative "inlay_hint_refresh"
require_relative "uri"
require_relative "../analysis/rule_catalog"
require_relative "../source/project_parse"

module Rigor
  module LanguageServer
    # LSP server lifecycle state machine + JSON-RPC method dispatcher. State machine: `:uninitialized` →
    # `:initialized` → `:shutdown` → `:exited`. {#dispatch} routes (method, params) to the matching handler and
    # returns the response payload (`nil` for notifications); out-of-state requests return
    # `ServerNotInitialized` (-32002) / `InvalidRequest` (-32600), and an unknown or unwired method returns
    # `MethodNotFound` (-32601). Full v1 capability surface (document sync, publishDiagnostics,
    # hover, completion, sig-help, folding, selection, and watched-file invalidation) is implemented.
    class Server # rubocop:disable Metrics/ClassLength
      # JSON-RPC error codes per LSP spec § "Response Message".
      ERROR_PARSE_ERROR      = -32_700
      ERROR_INVALID_REQUEST  = -32_600
      ERROR_METHOD_NOT_FOUND = -32_601
      ERROR_INVALID_PARAMS   = -32_602
      ERROR_INTERNAL_ERROR   = -32_603
      # LSP-specific reserved codes.
      ERROR_SERVER_NOT_INITIALIZED = -32_002
      ERROR_INVALID_REQUEST_AFTER_SHUTDOWN = -32_600

      # A handler's params are not the shape the method takes (#3521); {#dispatch} answers it with InvalidParams.
      class InvalidParams < StandardError; end
      private_constant :InvalidParams

      # `TextDocumentSyncKind::Incremental = 2`: `didChange` carries range edits, which `IncrementalSync`
      # splices into the buffer the table already holds instead of re-sending — and re-parsing — the whole
      # document on every keystroke. The full-text entry form (a `contentChanges` entry with no `range`) stays
      # legal under this mode and is still handled.
      TEXT_DOCUMENT_SYNC_INCREMENTAL = 2

      # LSP `PositionEncodingKind`. UTF-16 is the protocol default and the encoding `IncrementalSync` does its
      # offset arithmetic in; advertising it explicitly states the contract rather than leaving it implied.
      POSITION_ENCODING_UTF16 = "utf-16"

      # Methods callable BEFORE `initialize`. Per LSP spec § 3 only `initialize` and `exit` are allowed
      # pre-initialization; every other request returns `ServerNotInitialized`. We also accept `shutdown` so a
      # sequence like `initialize → shutdown → exit` (the conformance harness) round-trips even when the
      # client skips real work.
      PRE_INITIALIZE_METHODS = %w[initialize shutdown exit].freeze

      # Issue #3493 — the requests that type a buffer, each dispatched inside its own {RequestScope}: the run scope
      # `rigor check` types in, opened and released per request. `textDocument/definition` (#3561) is one: its local
      # lane types nothing, and the later lanes of #143 do.
      TYPED_REQUESTS = %w[
        textDocument/hover textDocument/inlayHint textDocument/codeAction textDocument/signatureHelp
        textDocument/completion textDocument/definition textDocument/references
      ].freeze

      attr_reader :state, :exit_code, :buffer_table, :publisher,
                  :hover_provider, :document_symbol_provider, :completion_provider,
                  :signature_help_provider, :folding_range_provider,
                  :selection_range_provider, :inlay_hint_provider, :code_action_provider, :definition_provider,
                  :references_provider, :rename_provider, :project_context,
                  :editor_settings

      # @param completion_provider —
      #   resolves `textDocument/completion`. Nil → `MethodNotFound`.
      # @param signature_help_provider —
      #   resolves `textDocument/signatureHelp`. Nil → `MethodNotFound`.
      # @param project_context — the per-session cache of
      #   `Environment` + `Cache::Store` the providers read on every request. When present,
      #   `workspace/didChangeWatchedFiles` and `workspace/didChangeConfiguration` invalidate the cache; nil
      #   means "no project context": each request rebuilds env from scratch (mainly for specs and backward
      #   compatibility).
      # @param code_action_provider — resolves `textDocument/codeAction` (#2728) and owns the commands
      #   `workspace/executeCommand` runs. Nil → `MethodNotFound` for both.
      # @param definition_provider — resolves `textDocument/definition` (#3561). Nil → `MethodNotFound`.
      # @param references_provider — resolves `textDocument/references` (#3567). Nil → `MethodNotFound`.
      # @param rename_provider — resolves `textDocument/prepareRename` and `textDocument/rename` (#3565). Nil →
      #   `MethodNotFound` for both.
      # @param writer — where the server sends its own requests to the client (`window/showDocument`); the writer the
      #   loop answers through. Nil → a command that needs it does nothing.
      # @param log — receives one line per ignored editor setting (#2726). Defaults to `warn`: the server's
      #   STDERR, which the wire log captures and editors show in their server output.
      def initialize(buffer_table: BufferTable.new, publisher: nil, # rubocop:disable Metrics/ParameterLists
                     hover_provider: nil, document_symbol_provider: nil,
                     completion_provider: nil, signature_help_provider: nil,
                     folding_range_provider: nil, selection_range_provider: nil,
                     inlay_hint_provider: nil, code_action_provider: nil, definition_provider: nil,
                     references_provider: nil, rename_provider: nil, project_context: nil, writer: nil,
                     log: ->(message) { warn "rigor-lsp: #{message}" })
        @state = :uninitialized
        @exit_code = nil
        @buffer_table = buffer_table
        @publisher = publisher
        @hover_provider = hover_provider
        @document_symbol_provider = document_symbol_provider
        @completion_provider = completion_provider
        @signature_help_provider = signature_help_provider
        @folding_range_provider = folding_range_provider
        @selection_range_provider = selection_range_provider
        @inlay_hint_provider = inlay_hint_provider
        @code_action_provider = code_action_provider
        @definition_provider = definition_provider
        @references_provider = references_provider
        @rename_provider = rename_provider
        @project_context = project_context
        @writer = writer
        @client_capabilities = {}
        @outgoing_request_id = 0
        @log = log
        # The editor side before the merge with the project (#2726): what an ignored value falls back to.
        @editor_input = EditorSettings::DEFAULT
        @editor_settings = EditorSettings::DEFAULT
        @inlay_refresh = InlayHintRefresh.new(writer: writer)
        # A save round re-reads `.rigor.yml`, whose `lsp.inlay_hints` can move the kinds in force.
        @publisher.after_reload = method(:refresh_inlay_hints) if @publisher.respond_to?(:after_reload=)
      end

      # @return true once the client has called `exit` and
      #   the server has set its terminal exit code. The CLI loop
      #   reads this between dispatches to know when to stop.
      def exited?
        @state == :exited
      end

      # Routes one LSP method call.
      #
      # @param method — the LSP method name (e.g. "initialize").
      # @param params — the LSP `params` payload (Hash for
      #   request / notification methods; nil for the empty case).
      # @return one of:
      #   - the response result Hash for request methods,
      #   - nil for notification methods,
      #   - { error: { code:, message: } } for state / shape errors.
      def dispatch(method, params = nil)
        return state_violation_response(method) unless method_allowed_in_state?(method)

        # Issue #4123 — a handler's parse of project source reads the project's `target_ruby`.
        Source::ProjectParse.with_target(@project_context&.configuration&.target_ruby) do
          next route(method, params) unless TYPED_REQUESTS.include?(method)

          RequestScope.run(@project_context&.configuration) { route(method, params) }
        end
      rescue InvalidParams => e
        # Issue #3521: a request answers InvalidParams and the session goes on; the loop drops the answer to a
        # notification, so the log line is all a malformed notification leaves.
        @log.call("#{method}: #{e.message}")
        rpc_error(ERROR_INVALID_PARAMS, e.message)
      end

      private

      def route(method, params) # rubocop:disable Metrics/CyclomaticComplexity, Metrics/AbcSize
        case method
        when "initialize"             then handle_initialize(params)
        when "initialized"            then handle_initialized
        when "shutdown"               then handle_shutdown
        when "exit"                   then handle_exit
        when "textDocument/didOpen"   then handle_did_open(params)
        when "textDocument/didChange" then handle_did_change(params)
        when "textDocument/didSave"   then handle_did_save(params)
        when "textDocument/didClose"  then handle_did_close(params)
        when "textDocument/hover"               then handle_hover(params)
        when "textDocument/documentSymbol"      then handle_document_symbol(params)
        when "textDocument/completion"          then handle_completion(params)
        when "textDocument/signatureHelp"       then handle_signature_help(params)
        when "textDocument/foldingRange"        then handle_folding_range(params)
        when "textDocument/selectionRange"      then handle_selection_range(params)
        when "textDocument/inlayHint"           then handle_inlay_hint(params)
        when "textDocument/codeAction"          then handle_code_action(params)
        when "textDocument/definition"          then handle_definition(params)
        when "textDocument/references"          then handle_references(params)
        when "textDocument/prepareRename"       then handle_prepare_rename(params)
        when "textDocument/rename"              then handle_rename(params)
        when "workspace/executeCommand"         then handle_execute_command(params)
        when "workspace/didChangeWatchedFiles"  then handle_did_change_watched_files(params)
        when "workspace/didChangeConfiguration" then handle_did_change_configuration(params)
        else
          method_not_found(method)
        end
      end

      def method_allowed_in_state?(method)
        case @state
        when :uninitialized then PRE_INITIALIZE_METHODS.include?(method)
        when :initialized   then method != "initialize"
        when :shutdown      then method == "exit"
        when :exited        then false
        end
      end

      def state_violation_response(method)
        case @state
        when :uninitialized
          rpc_error(
            ERROR_SERVER_NOT_INITIALIZED,
            "method #{method.inspect} requires `initialize` first"
          )
        when :initialized
          rpc_error(
            ERROR_INVALID_REQUEST,
            "method #{method.inspect} is not valid after `initialize` has succeeded"
          )
        when :shutdown
          rpc_error(
            ERROR_INVALID_REQUEST_AFTER_SHUTDOWN,
            "method #{method.inspect} is not valid after `shutdown`; only `exit` is accepted"
          )
        when :exited
          rpc_error(ERROR_INVALID_REQUEST, "server has exited")
        end
      end

      # Per LSP spec § "Server lifecycle / initialize": the server responds with its capabilities. Each later
      # slice extends `advertised_capabilities` with the handler it wires; clients asking for unadvertised
      # methods get `MethodNotFound`.
      #
      # Issue #2726 — `initializationOptions` carries the editor settings, so the first publish already honours them.
      def handle_initialize(params)
        @state = :initialized
        capabilities = params.is_a?(Hash) ? params[:capabilities] : nil
        @client_capabilities = capabilities.is_a?(Hash) ? capabilities : {}
        apply_editor_settings(params.is_a?(Hash) ? params[:initializationOptions] : nil)
        refresh_support = !@inlay_hint_provider.nil? &&
                          client_capability(:workspace, :inlayHint, :refreshSupport) == true
        @inlay_refresh.start(supported: refresh_support) { inlay_kinds }
        {
          capabilities: advertised_capabilities,
          serverInfo: {
            name: "rigor-lsp",
            version: Rigor::VERSION
          }
        }
      end

      def advertised_capabilities
        caps = {
          positionEncoding: POSITION_ENCODING_UTF16,
          textDocumentSync: {
            openClose: true,
            change: TEXT_DOCUMENT_SYNC_INCREMENTAL,
            # `includeText: false` — the round reads the file the client just wrote, so the payload's copy
            # would be redundant. See `handle_did_save`.
            save: { includeText: false }
          }
        }
        caps[:hoverProvider] = true if @hover_provider
        caps[:documentSymbolProvider] = true if @document_symbol_provider
        if @completion_provider
          caps[:completionProvider] = {
            # `.` for method completion; `:` for constant-path completion (slice 6). The server detects which
            # form by looking one character back when `:` triggers.
            triggerCharacters: [".", ":"],
            # v1 eager — full payload returned on first request. Resolve becomes relevant if large
            # enumerations (Object descendants) become noticeable.
            resolveProvider: false
          }
        end
        if @signature_help_provider
          caps[:signatureHelpProvider] = {
            # `(` opens the argument list; `,` advances to the next argument. Editors retrigger on both.
            triggerCharacters: ["(", ","]
          }
        end
        caps[:foldingRangeProvider] = true if @folding_range_provider
        caps[:selectionRangeProvider] = true if @selection_range_provider
        caps[:inlayHintProvider] = true if @inlay_hint_provider
        caps.merge!(navigation_capabilities)
        if @code_action_provider
          caps[:codeActionProvider] = { codeActionKinds: CodeActionProvider::KINDS }
          caps[:executeCommandProvider] = { commands: CodeActionProvider::COMMANDS }
        end
        caps
      end

      # `initialized` is a notification — no response body. Nothing is registered here yet: the server handles
      # `workspace/didChangeWatchedFiles` when a client sends it, but does not register for it dynamically.
      #
      # Issue #2231 — the configuration the server started with is audited here, the first point at which the
      # client is listening, so a `.rigor.yml` key that does nothing is named in the editor as `rigor check`
      # names it on STDERR.
      def handle_initialized
        @publisher&.announce_config_warnings
        nil
      end

      def handle_shutdown
        @state = :shutdown
        # Drop any in-flight debounced publishes so they don't fire after the client has stopped listening.
        @publisher&.cancel_pending
        # Issue #3493 — and no inlay-hint refresh from a save round still running: one it is sending goes out first.
        @inlay_refresh.stop
        nil
      end

      def handle_exit
        @exit_code = @state == :shutdown ? 0 : 1
        @state = :exited
        nil
      end

      # textDocument/didOpen notification. Per LSP spec § the `textDocument` payload carries `uri`,
      # `languageId`, `version`, and the full initial `text`. Triggers a `publishDiagnostics` push when a
      # publisher is wired.
      def handle_did_open(params)
        doc = param(params, :textDocument)
        uri = param(doc, :uri)
        @buffer_table.open(
          uri: uri,
          bytes: param(doc, :text),
          version: param(doc, :version)
        )
        note_buffers
        @publisher&.publish_for(uri)
        nil
      end

      # textDocument/didChange under INCREMENTAL sync. Every `contentChanges` entry is applied in order, each
      # against the result of the previous — an entry with a `range` splices that span, an entry without one is
      # the full new document text. The application (and its UTF-16 offset arithmetic) lives in
      # `IncrementalSync`; the table keeps the last known-good text and flags the URI when a change cannot be
      # applied. Triggers `publishDiagnostics` either way: a desynchronised buffer publishes an EMPTY set,
      # which clears the markers instead of leaving stale ones on screen.
      #
      # Issue #3521: once the URI is known, a change that cannot be read (a missing `contentChanges` or `version`, or
      # any exception while applying it) marks the URI desynchronised before the error is answered, so no later range
      # edit splices into text the editor has moved past.
      def handle_did_change(params)
        doc = param(params, :textDocument)
        uri = param(doc, :uri)
        begin
          changes = param(params, :contentChanges)
          return nil if changes.is_a?(Array) && changes.empty?

          @buffer_table.apply_changes(uri: uri, changes: changes, version: param(doc, :version))
        rescue StandardError => e
          @buffer_table.desynchronize(uri: uri, reason: e.message)
          publish_change(uri)
          raise
        end
        publish_change(uri)
        nil
      end

      def publish_change(uri)
        note_buffers
        @publisher&.publish_for(uri)
      end

      # textDocument/didSave notification. Marks the buffer clean — the client has written it, so the held
      # text and the file on disk agree — and starts a whole-project publish round (#246).
      #
      # This is where whole-project scope lives, rather than on `didChange`: a round costs ~0.6s on a
      # mid-sized project against a 250ms `didChange` p50 budget, and "the rest of the project catches up"
      # is what saving means to the user. Because the saved bytes are the bytes on disk, the round needs no
      # buffer binding at all. Design: `docs/design/20260517-language-server.md` § "Whole-project publishes
      # on save".
      def handle_did_save(params)
        uri = param(param(params, :textDocument), :uri)
        @buffer_table.save(uri: uri)
        note_buffers
        @publisher&.publish_project(uri)
        nil
      end

      # textDocument/hover REQUEST. Slice 5 returns either a `Hover` payload (markdown contents wrapping type
      # + erased-RBS info) or nil when no expression is at the queried position. Nil maps to `result: null`
      # per LSP spec; clients suppress the popup. Returns `MethodNotFound` when no hover_provider is wired.
      def handle_hover(params)
        return method_not_found("textDocument/hover") unless @hover_provider

        doc = param(params, :textDocument)
        pos = param(params, :position)
        @hover_provider.provide(
          uri: param(doc, :uri),
          line: param(pos, :line),
          character: param(pos, :character)
        )
      end

      # workspace/didChangeWatchedFiles NOTIFICATION. Invalidates the ProjectContext so cached pre-pass /
      # Environment is rebuilt on the next request, and re-publishes the open buffers against the new world
      # (ADR-124). Slice 7's floor: any watched file change triggers a full context rebuild. Per-file surgical
      # invalidation (per design doc § "Project context refresh") is a follow-up; this is the LSP-correct floor.
      def handle_did_change_watched_files(_params)
        @project_context&.invalidate!
        @publisher&.republish_open
        nil
      end

      # workspace/didChangeConfiguration NOTIFICATION. Replaces the editor settings with the `settings` payload
      # (#2726; a key the client leaves out returns to its default; `settings: null`, or a payload or value that is
      # ignored, leaves the current settings standing) and invalidates the context so the next read picks up any
      # external config changes (.rigor.yml / Gemfile.lock / etc). The re-publish applies the new settings to every
      # open buffer without a restart, and the client is asked to refresh its inlay hints when the kinds in force moved
      # (#3493).
      def handle_did_change_configuration(params)
        settings = params.is_a?(Hash) ? params[:settings] : params
        apply_editor_settings(settings)
        refresh_inlay_hints
        @project_context&.invalidate!
        @publisher&.republish_open
        nil
      end

      # textDocument/inlayHint REQUEST (#2727). The kinds in force are the editor's settings merged with the project's
      # `lsp.inlay_hints` switches as the configuration stands now, so a `.rigor.yml` reload applies without a
      # `didChangeConfiguration`.
      def handle_inlay_hint(params)
        return method_not_found("textDocument/inlayHint") unless @inlay_hint_provider

        @inlay_hint_provider.provide(
          uri: param(param(params, :textDocument), :uri),
          range: param(params, :range),
          settings: effective_editor_settings
        )
      end

      # textDocument/codeAction REQUEST (#2728). Suppression edits are offered only to a client that applies versioned
      # `documentChanges`, so a stale edit is refused by the client instead of landing on moved lines.
      def handle_code_action(params)
        return method_not_found("textDocument/codeAction") unless @code_action_provider

        context = params[:context]
        range = params[:range]
        @code_action_provider.provide(
          uri: param(param(params, :textDocument), :uri),
          context: context.is_a?(Hash) ? context : {},
          range: range.is_a?(Hash) ? range : nil,
          versioned_edits: client_capability(:workspace, :workspaceEdit, :documentChanges) == true,
          signature_client: signature_client
        )
      end

      # textDocument/definition REQUEST (#3561). The answer is `LocationLink[]` for a client that declares
      # `textDocument.definition.linkSupport`, else `Location[]`, or null.
      def handle_definition(params)
        return method_not_found("textDocument/definition") unless @definition_provider

        doc = param(params, :textDocument)
        pos = param(params, :position)
        @definition_provider.provide(
          uri: param(doc, :uri),
          line: param(pos, :line),
          character: param(pos, :character),
          link_support: client_capability(:textDocument, :definition, :linkSupport) == true
        )
      end

      # textDocument/references REQUEST (#3567): `Location[]` or null. What the answer leaves out is counted in a
      # `window/showMessage` and listed in a `window/logMessage`, both sent before the response.
      def handle_references(params)
        return method_not_found("textDocument/references") unless @references_provider

        pos = params.fetch(:position)
        context = params[:context]
        @references_provider.provide(
          uri: params.fetch(:textDocument).fetch(:uri), line: pos.fetch(:line), character: pos.fetch(:character),
          include_declaration: context.is_a?(Hash) && context[:includeDeclaration] == true,
          notify: ->(method, payload) { @writer&.write(method: method, params: payload) }
        )
      end

      def navigation_capabilities
        caps = {}
        caps[:definitionProvider] = true if @definition_provider
        caps[:referencesProvider] = true if @references_provider
        caps[:renameProvider] = rename_capability if @rename_provider
        caps
      end

      # `RenameOptions` is legal only for a client that declares `textDocument.rename.prepareSupport` (LSP 3.17
      # § "Rename Request"); any other client gets the boolean and sends `textDocument/rename` unprepared.
      def rename_capability
        return true unless client_capability(:textDocument, :rename, :prepareSupport) == true

        { prepareProvider: true }
      end

      # textDocument/prepareRename REQUEST (#3565): `{ range, placeholder }`, null, or a `RequestFailed` refusal.
      def handle_prepare_rename(params)
        return method_not_found("textDocument/prepareRename") unless @rename_provider

        pos = param(params, :position)
        @rename_provider.prepare(
          uri: param(param(params, :textDocument), :uri), line: param(pos, :line), character: param(pos, :character),
          versioned_edits: client_capability(:workspace, :workspaceEdit, :documentChanges) == true
        )
      end

      # textDocument/rename REQUEST (#3565). The answer is recomputed from the buffer; nothing `prepareRename`
      # answered is trusted. The edit is a versioned `documentChanges`, so a client that has moved on refuses it.
      def handle_rename(params)
        return method_not_found("textDocument/rename") unless @rename_provider

        pos = param(params, :position)
        @rename_provider.rename(
          uri: param(param(params, :textDocument), :uri), line: param(pos, :line), character: param(pos, :character),
          new_name: param(params, :newName),
          versioned_edits: client_capability(:workspace, :workspaceEdit, :documentChanges) == true
        )
      end

      # What the signature action's edit needs the client to apply: change annotations (the edit asks for a preview)
      # and, for a `sig/` file that does not exist yet, file creation.
      def signature_client
        SignatureAction::Client.new(
          change_annotations: client_capability(:workspace, :workspaceEdit, :changeAnnotationSupport).is_a?(Hash),
          create_files: Array(client_capability(:workspace, :workspaceEdit, :resourceOperations)).include?("create")
        )
      end

      # workspace/executeCommand REQUEST (#2728). The one command opens a rule's documentation: by asking the client to
      # show the URL (`window/showDocument`, external) when it supports that, else by a `window/showMessage` naming it.
      def handle_execute_command(params)
        return method_not_found("workspace/executeCommand") unless @code_action_provider

        command = params.is_a?(Hash) ? params[:command] : nil
        arguments = params.is_a?(Hash) ? params[:arguments] : nil
        rule = Array(arguments).first
        unless command == CodeActionProvider::OPEN_DOCUMENTATION_COMMAND && rule.is_a?(String)
          return rpc_error(ERROR_INVALID_PARAMS, "unknown command or arguments: #{command.inspect}")
        end

        url = Analysis::RuleCatalog.documentation_url(rule)
        return rpc_error(ERROR_INVALID_PARAMS, "no documentation for rule #{rule.inspect}") if url.nil?

        open_external(url, rule)
        nil
      end

      def open_external(url, rule)
        return if @writer.nil?

        if client_capability(:window, :showDocument, :support) == true
          @outgoing_request_id += 1
          @writer.write(id: "rigor-#{@outgoing_request_id}", method: "window/showDocument",
                        params: { uri: url, external: true })
        else
          @writer.write(method: "window/showMessage",
                        params: { type: 3, message: "Rigor documentation for #{rule}: #{url}" })
        end
      end

      def client_capability(*keys)
        keys.reduce(@client_capabilities) { |node, key| node.is_a?(Hash) ? node[key] : nil }
      end

      # textDocument/selectionRange REQUEST. Routes to the selection-range provider when wired;
      # `MethodNotFound` otherwise.
      def handle_selection_range(params)
        return method_not_found("textDocument/selectionRange") unless @selection_range_provider

        doc = param(params, :textDocument)
        positions = param(params, :positions)
        @selection_range_provider.provide(param(doc, :uri), positions)
      end

      # textDocument/foldingRange REQUEST. Routes to the folding-range provider when wired; `MethodNotFound`
      # otherwise.
      def handle_folding_range(params)
        return method_not_found("textDocument/foldingRange") unless @folding_range_provider

        doc = param(params, :textDocument)
        @folding_range_provider.provide(param(doc, :uri))
      end

      # textDocument/signatureHelp REQUEST. Routes to the signature-help provider when wired; `MethodNotFound`
      # otherwise.
      def handle_signature_help(params)
        return method_not_found("textDocument/signatureHelp") unless @signature_help_provider

        doc = param(params, :textDocument)
        pos = param(params, :position)
        context = params[:context]
        @signature_help_provider.provide(
          uri: param(doc, :uri),
          line: param(pos, :line),
          character: param(pos, :character),
          context: context
        )
      end

      # textDocument/completion REQUEST. Routes to the completion provider when wired; `MethodNotFound`
      # otherwise.
      def handle_completion(params)
        return method_not_found("textDocument/completion") unless @completion_provider

        doc = param(params, :textDocument)
        pos = param(params, :position)
        context = params[:context] || {}
        @completion_provider.provide(
          uri: param(doc, :uri),
          line: param(pos, :line),
          character: param(pos, :character),
          trigger_character: context[:triggerCharacter]
        )
      end

      # textDocument/documentSymbol REQUEST. Returns the document-symbol outline for the buffer at the
      # requested URI. Returns `MethodNotFound` when no provider is wired.
      def handle_document_symbol(params)
        return method_not_found("textDocument/documentSymbol") unless @document_symbol_provider

        doc = param(params, :textDocument)
        @document_symbol_provider.provide(param(doc, :uri))
      end

      # textDocument/didClose. Drops the buffer table entry AND publishes an empty diagnostic set so clients
      # clear inline markers — per LSP spec § "publishDiagnostics" the standard way to indicate "no
      # diagnostics remain for this URI".
      def handle_did_close(params)
        doc = param(params, :textDocument)
        uri = param(doc, :uri)
        @buffer_table.close(uri: uri)
        note_buffers
        @publisher&.publish_empty(uri)
        nil
      end

      # Issue #2726 — parses the client's `rigor` section and merges it with the project's switches. What an ignored
      # value falls back to is the editor's own previous input, never the merged settings: a kind the project
      # switches off must come back as the editor left it once the project stops switching it off.
      def apply_editor_settings(raw)
        @editor_input = EditorSettings.parse(raw, log: @log, current: @editor_input)
        @editor_settings = effective_editor_settings
        @publisher.editor_settings = @editor_settings if @publisher.respond_to?(:editor_settings=)
      end

      def effective_editor_settings
        EditorSettings.effective(@editor_input, project: project_switches)
      end

      # Issue #3493 — sends `workspace/inlayHint/refresh` when the inlay-hint kinds in force are not the ones last
      # recorded ({InlayHintRefresh}). Called after a `didChangeConfiguration` on the dispatch thread, and after a
      # save round's configuration reload on the round's thread; `shutdown` stops it ({InlayHintRefresh#stop}).
      def refresh_inlay_hints = @inlay_refresh.note { inlay_kinds }

      def inlay_kinds = InlayHintProvider.enabled_kinds(effective_editor_settings)

      # Issue #2727 — the project's `lsp.inlay_hints` switches, from the configuration as last loaded.
      def project_switches
        configuration = @project_context&.configuration
        return {} unless configuration.respond_to?(:lsp_inlay_hints)

        { inlay_hints: configuration.lsp_inlay_hints }
      end

      # Issue #1700 — hands the open Ruby buffers to the project context, which rebuilds its environment when
      # they change the set of required features the vendored signatures are gated on.
      #
      # ADR-134 WD7 — and hands it the table's current entries, so the position-index cache drops the slot of a
      # document that closed or whose buffer this change superseded.
      def note_buffers
        if @project_context.respond_to?(:retain_positions)
          @project_context.retain_positions(@buffer_table.uris.filter_map { |uri| @buffer_table[uri] })
        end
        return unless @project_context.respond_to?(:note_buffers)

        sources = @buffer_table.uris.each_with_object({}) do |uri, acc|
          path = Uri.to_path(uri)
          entry = @buffer_table[uri]
          acc[File.expand_path(path)] = entry.bytes if path&.end_with?(".rb") && entry
        end
        @project_context.note_buffers(sources)
      end

      # The member `key` of the params object `container`. Raises {InvalidParams} when `container` is not an object or
      # has no such member, so a malformed message is answered instead of ending the session (#3521).
      def param(container, key)
        unless container.is_a?(Hash) && container.key?(key)
          raise InvalidParams, "params: expected an object with `#{key}`"
        end

        container[key]
      end

      def method_not_found(method)
        rpc_error(ERROR_METHOD_NOT_FOUND, "method not found: #{method.inspect}")
      end

      def rpc_error(code, message)
        { error: { code: code, message: message } }
      end
    end
  end
end
