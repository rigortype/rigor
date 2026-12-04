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
    # A frame {FrameReader} could not parse (no `Content-Length`, a body that is not JSON) is answered in its place
    # with `ParseError` (-32700) and `id: null` per JSON-RPC spec § 5.1, and a message that is not a JSON object with
    # `InvalidRequest` (-32600); reading goes on (#3521). A reader that raises `JSON::ParserError` instead, as the
    # gem's `Io::Reader` does, gets the same `ParseError` once the messages read before it are handled, and reading
    # stops there, as it stops at EOF.
    class Loop
      ERROR_REQUEST_CANCELLED = -32_800
      ERROR_CONTENT_MODIFIED  = -32_801

      CANCEL_METHOD = "$/cancelRequest"
      DID_CHANGE_METHOD = "textDocument/didChange"

      # Requests answered against one document's text at the version the client sent them for.
      POSITION_REQUESTS = %w[
        textDocument/hover textDocument/inlayHint textDocument/codeAction textDocument/signatureHelp
        textDocument/completion textDocument/documentSymbol textDocument/selectionRange textDocument/definition
        textDocument/prepareRename textDocument/rename
      ].freeze

      # Lifecycle requests keep their meaning whatever the client cancels.
      UNCANCELLABLE_REQUESTS = %w[initialize shutdown].freeze

      # What the reader thread puts on the inbox besides a message.
      EndOfInput = Struct.new(:error)
      private_constant :EndOfInput

      # @param log — receives one line per exception a handler raised (#3521). Defaults to `warn`: the server's
      #   STDERR, which the wire log captures.
      def initialize(reader:, writer:, server:, log: ->(message) { warn "rigor-lsp: #{message}" })
        @reader = reader
        @writer = writer
        @server = server
        @log = log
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

      # A well-formed cancel notification is consumed here. Anything else is queued for {#handle}, a malformed
      # cancel included: it is answered, or ignored, as the server answered it before #3493.
      def take(message, pending, cancelled)
        id = cancel_target(message)
        if id.nil?
          pending << message
        elsif pending.any? { |queued| queued.is_a?(Hash) && queued[:id] == id && cancellable?(queued) }
          cancelled[id] = true
        end
      end

      # The request id a `$/cancelRequest` notification names, or nil when the message is not one: it is not a
      # notification, its params are not an object, or its `id` is not an Integer or a String.
      def cancel_target(message)
        return nil unless message.is_a?(Hash) && message[:method] == CANCEL_METHOD && !message.key?(:id)

        params = message[:params]
        return nil unless params.is_a?(Hash)

        id = params[:id]
        id if id.is_a?(Integer) || id.is_a?(String)
      end

      def cancellable?(message)
        !message[:method].nil? && !UNCANCELLABLE_REQUESTS.include?(message[:method])
      end

      def handle(message, pending, cancelled)
        return reject(message) unless message.is_a?(Hash)

        method = message[:method]
        params = message[:params]
        id = message[:id]
        # A response to a request the server sent (`window/showDocument`, #2728): nothing waits on it.
        return if method.nil? && !id.nil?

        unless id.nil?
          error = withheld(message, pending, cancelled.delete(id))
          return @writer.write(id: id, error: error) if error && @server.state == :initialized
        end

        result = dispatch(method, params)
        return if id.nil? # notification — no response.

        write_response(id, result)
      end

      # Issue #3521: an exception a handler or provider raises ends only the message that raised it. A request
      # answers `InternalError` (-32603); a notification is dropped. Either way the exception is logged. Only the
      # dispatch is covered, so a failing writer still ends the loop, and only `StandardError`, so a signal or `exit`
      # still ends the process.
      def dispatch(method, params)
        @server.dispatch(method, params)
      rescue StandardError => e
        @log.call("#{method} raised #{e.class}: #{e.message}\n  #{Array(e.backtrace).first(5).join("\n  ")}")
        { error: { code: Server::ERROR_INTERNAL_ERROR, message: "#{method}: #{e.message}" } }
      end

      # Issue #3521: a frame the reader could not parse answers its error, and a JSON value that is not an object
      # (a batch included, which LSP does not use) answers InvalidRequest, both with `id: null`; the session goes on.
      def reject(message)
        error = if message.is_a?(FrameReader::Malformed)
                  { code: message.code, message: message.message }
                else
                  { code: Server::ERROR_INVALID_REQUEST, message: "a message must be a JSON object" }
                end
        @writer.write(id: nil, error: error)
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

        uri = document_uri(message)
        return false if uri.nil?

        pending.any? do |queued|
          queued.is_a?(Hash) && queued[:method] == DID_CHANGE_METHOD && document_uri(queued) == uri
        end
      end

      # `params.textDocument.uri` when each step is an object, so a malformed message is left to {Server#dispatch}.
      def document_uri(message)
        params = message[:params]
        document = params[:textDocument] if params.is_a?(Hash)
        document[:uri] if document.is_a?(Hash)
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
