# frozen_string_literal: true

require "json"
require "language_server-protocol"

module Rigor
  module LanguageServer
    # JSON-RPC dispatch loop. Drains messages from `reader`, routes each to `server.dispatch`, and writes
    # responses back through `writer`. Stops when either the reader hits EOF (client closed its end of the
    # pipe) or the server transitions to `:exited`.
    #
    # The Loop knows the request / notification distinction from the presence of the `id` field on the inbound
    # JSON-RPC envelope:
    #
    # - Request (`id` present) → ALWAYS gets a response (success or error). `Server#dispatch` returning nil
    #   for a request maps to `result: null` per the LSP shutdown contract.
    # - Notification (`id` absent) → NEVER gets a response. The dispatcher's return value is discarded.
    #
    # Messages are still handled one at a time, in arrival order, on the thread that calls {#run}. A reader
    # thread reads ahead into a queue, so while one request runs the ones behind it are already known (#3493):
    #
    # - `$/cancelRequest` marks a request still queued; when the loop reaches it, it answers `RequestCancelled`
    #   (-32800) without dispatching it. A request already running is not interrupted, and a cancel for one is
    #   dropped. `initialize` and `shutdown` are never cancelled.
    # - A position request (see {POSITION_REQUESTS}) whose document has a `didChange` queued behind it answers
    #   `ContentModified` (-32801) instead of typing text the client has already replaced.
    #
    # Both apply only once the server is initialized; any other request or notification is dispatched as before.
    #
    # JSON parse errors at the framing boundary surface as an LSP `ParseError` (-32700) response with
    # `id: null` per JSON-RPC spec § 5.1, written after the messages read before the malformed frame are
    # handled. Reading stops at the parse error, as it stops at EOF.
    class Loop
      ERROR_REQUEST_CANCELLED = -32_800
      ERROR_CONTENT_MODIFIED  = -32_801

      CANCEL_METHOD = "$/cancelRequest"
      DID_CHANGE_METHOD = "textDocument/didChange"

      # Requests answered against one document's text at the version the client sent them for.
      POSITION_REQUESTS = %w[
        textDocument/hover textDocument/inlayHint textDocument/codeAction textDocument/signatureHelp
        textDocument/completion textDocument/documentSymbol textDocument/selectionRange
      ].freeze

      # Lifecycle requests keep their meaning whatever the client cancels.
      UNCANCELLABLE_REQUESTS = %w[initialize shutdown].freeze

      # What the reader thread puts on the inbox besides a message.
      EndOfInput = Struct.new(:error)
      private_constant :EndOfInput

      def initialize(reader:, writer:, server:)
        @reader = reader
        @writer = writer
        @server = server
      end

      def run
        inbox = Thread::Queue.new
        reader_thread = start_reader(inbox)
        pending = []
        cancelled = {}
        loop do
          end_of_input = fill(inbox, pending, cancelled)
          message = pending.shift
          break finish(end_of_input) if message.nil?

          handle(message, pending, cancelled)
          break if @server.exited?
        end
      ensure
        reader_thread&.kill if reader_thread&.alive?
      end

      private

      def start_reader(inbox)
        thread = Thread.new do
          @reader.read { |message| inbox << message }
          inbox << EndOfInput.new(nil)
        rescue StandardError => e
          inbox << EndOfInput.new(e)
        end
        thread.report_on_exception = false
        thread
      end

      # Moves what the reader has queued onto `pending`, blocking for one message only when nothing is pending.
      # A cancel is applied here, so it reaches a request queued before it. Returns the end-of-input marker once
      # the reader has stopped; it is kept on the inbox so later calls see it too.
      def fill(inbox, pending, cancelled)
        loop do
          item = pending.empty? ? inbox.pop : inbox.pop(true)
          if item.is_a?(EndOfInput)
            inbox << item
            return item
          end
          take(item, pending, cancelled)
        rescue ThreadError # the inbox is empty and something is pending
          return nil
        end
      end

      def take(message, pending, cancelled)
        if message[:method] == CANCEL_METHOD
          id = message.dig(:params, :id)
          cancelled[id] = true if !id.nil? && pending.any? { |queued| queued[:id] == id && cancellable?(queued) }
        else
          pending << message
        end
      end

      def cancellable?(message)
        !message[:method].nil? && !UNCANCELLABLE_REQUESTS.include?(message[:method])
      end

      def handle(message, pending, cancelled)
        method = message[:method]
        params = message[:params]
        id = message[:id]
        # A response to a request the server sent (`window/showDocument`, #2728): nothing waits on it.
        return if method.nil? && !id.nil?

        unless id.nil?
          error = withheld(message, pending, cancelled.delete(id))
          return @writer.write(id: id, error: error) if error && @server.state == :initialized
        end

        result = @server.dispatch(method, params)
        return if id.nil? # notification — no response.

        write_response(id, result)
      end

      # The error a queued request answers instead of running, or nil when it runs.
      def withheld(message, pending, cancelled_request)
        if cancelled_request
          { code: ERROR_REQUEST_CANCELLED, message: "request #{message[:id].inspect} was cancelled" }
        elsif content_modified?(message, pending)
          { code: ERROR_CONTENT_MODIFIED, message: "the document changed after this request was sent" }
        end
      end

      def content_modified?(message, pending)
        return false unless POSITION_REQUESTS.include?(message[:method])

        uri = message.dig(:params, :textDocument, :uri)
        return false if uri.nil?

        pending.any? do |queued|
          queued[:method] == DID_CHANGE_METHOD && queued.dig(:params, :textDocument, :uri) == uri
        end
      end

      # Reading stopped and every message read before it has been handled: a malformed frame is answered, any
      # other reader failure is raised from {#run}, as it was when the loop read on its own thread.
      def finish(end_of_input)
        error = end_of_input.error
        return if error.nil?
        raise error unless error.is_a?(JSON::ParserError)

        @writer.write(id: nil, error: { code: Server::ERROR_PARSE_ERROR, message: error.message })
      end

      # Maps the dispatcher's return value to a JSON-RPC response envelope. `Server#dispatch` returns one of
      # three shapes:
      #
      # - `{ error: {...} }` — surfaced as `{ id, error: {...} }`.
      # - any other Hash — surfaced as `{ id, result: hash }`.
      # - `nil` — surfaced as `{ id, result: null }` (the LSP `shutdown` contract).
      def write_response(id, result)
        if result.is_a?(Hash) && result.key?(:error)
          @writer.write(id: id, error: result[:error])
        else
          @writer.write(id: id, result: result)
        end
      end
    end
  end
end
