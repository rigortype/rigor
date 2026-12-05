# frozen_string_literal: true

module Rigor
  module LanguageServer
    # Issue #3493 — asks the client to request its inlay hints again (`workspace/inlayHint/refresh`) when the kinds in
    # force move: the editor's `inlayHints` settings merged with the project's `lsp.inlay_hints` switches
    # ({EditorSettings.effective}). A client keeps the hints it was last given until it asks again, so without the
    # request it goes on showing a kind that is now off, and shows no hint of a kind that is now on, until its next
    # edit or scroll.
    #
    # The kinds move on the dispatch thread (`workspace/didChangeConfiguration`) and on the save round's thread (the
    # round re-reads `.rigor.yml`). {#note} computes them and compares them under one lock, so the last call reads
    # both inputs after their last write, and two calls that see one move send one request. {#stop} takes the same
    # lock, so no request follows the shutdown response.
    class InlayHintRefresh
      METHOD = "workspace/inlayHint/refresh"

      # @param writer — where the request goes; nil sends nothing.
      def initialize(writer:)
        @writer = writer
        @lock = Mutex.new
        @supported = false
        @kinds = nil
        @sent = 0
      end

      # Records the kinds in force when the session starts, and sends nothing: the client has shown no hint yet.
      #
      # @param supported — whether the client advertised `workspace.inlayHint.refreshSupport` and the server answers
      #   `textDocument/inlayHint`.
      # @yieldreturn the kinds in force.
      def start(supported:)
        @lock.synchronize do
          @supported = supported
          @kinds = yield
        end
        nil
      end

      # Sends nothing from now on. `shutdown` calls it before the server answers, and it waits for a {#note} in progress
      # on the save round's thread, so that note's request goes out before the shutdown response and none after it.
      def stop
        @lock.synchronize { @supported = false }
        nil
      end

      # Sends the request when the kinds the block computes differ from the ones last recorded, and records them.
      #
      # @yieldreturn the kinds in force.
      def note
        @lock.synchronize do
          kinds = yield
          next if kinds == @kinds

          @kinds = kinds
          request if @supported
        end
        nil
      end

      private

      # The id is the server's own; the client's response carries nothing the server reads.
      def request
        return if @writer.nil?

        @sent += 1
        @writer.write(id: "rigor-inlay-refresh-#{@sent}", method: METHOD)
      end
    end
  end
end
