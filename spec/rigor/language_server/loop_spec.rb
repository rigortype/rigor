# frozen_string_literal: true

require "delegate"
require "json"
require "stringio"
require "rigor/language_server"
require "language_server-protocol"

RSpec.describe Rigor::LanguageServer::Loop do
  # Wraps one full `initialize → shutdown → exit` round-trip through the Loop, using IO.pipe pairs for the client →
  # server and server → client streams. Returns the parsed server-side responses in order.
  def run_loop(messages)
    server_in_r, server_in_w = IO.pipe   # client writes here; server reads.
    server_out_r, server_out_w = IO.pipe # server writes here; client reads.

    messages.each { |msg| write_frame(server_in_w, msg) }
    server_in_w.close

    server = Rigor::LanguageServer::Server.new
    described_class.new(
      reader: LanguageServer::Protocol::Transport::Io::Reader.new(server_in_r),
      writer: LanguageServer::Protocol::Transport::Io::Writer.new(server_out_w),
      server: server
    ).run
    server_out_w.close

    [server, read_frames(server_out_r)]
  end

  def write_frame(io, payload)
    body = JSON.generate(payload)
    io.write("Content-Length: #{body.bytesize}\r\n\r\n#{body}")
  end

  def read_frames(io)
    raw = io.read
    frames = []
    offset = 0
    while (match = raw.byteslice(offset..).match(/Content-Length: (\d+)\r\n\r\n/i))
      length = match[1].to_i
      header_end = offset + match.end(0)
      frames << JSON.parse(raw.byteslice(header_end, length), symbolize_names: true)
      offset = header_end + length
    end
    frames
  end

  describe "happy path — initialize → shutdown → exit" do
    let(:result) do
      run_loop([
                 { jsonrpc: "2.0", id: 1, method: "initialize", params: { processId: 0, capabilities: {} } },
                 { jsonrpc: "2.0", id: 2, method: "shutdown" },
                 { jsonrpc: "2.0", method: "exit" }
               ])
    end

    it "returns the initialize response with the advertised capabilities + serverInfo" do
      _server, frames = result

      expect(frames[0]).to include(jsonrpc: "2.0", id: 1)
      expect(frames[0][:result][:serverInfo]).to include(name: "rigor-lsp")
      # textDocumentSync (INCREMENTAL) is always advertised.
      expect(frames[0][:result][:capabilities]).to include(:textDocumentSync)
    end

    it "returns null result for the shutdown request" do
      _server, frames = result

      expect(frames[1]).to include(jsonrpc: "2.0", id: 2, result: nil)
    end

    it "writes no response for the `exit` notification" do
      _server, frames = result

      # Two frames total: initialize + shutdown. exit is a notification.
      expect(frames.size).to eq(2)
    end

    it "exits cleanly with exit_code = 0 after the round-trip" do
      server, = result

      expect(server).to be_exited
      expect(server.exit_code).to eq(0)
    end
  end

  describe "error envelope" do
    it "returns ServerNotInitialized for non-lifecycle requests before initialize" do
      _server, frames = run_loop([
                                   { jsonrpc: "2.0", id: 1, method: "textDocument/hover", params: {} },
                                   { jsonrpc: "2.0", method: "exit" }
                                 ])

      expect(frames[0]).to include(id: 1)
      expect(frames[0][:error]).to include(
        code: Rigor::LanguageServer::Server::ERROR_SERVER_NOT_INITIALIZED
      )
    end
  end

  # Issue #2728 — the client's answer to a request the server sent (`window/showDocument`) is not a request: answering
  # it would send the client a response to its own response.
  describe "a response from the client" do
    it "writes nothing back" do
      _server, frames = run_loop([
                                   { jsonrpc: "2.0", id: 1, method: "initialize", params: {} },
                                   { jsonrpc: "2.0", id: "rigor-1", result: { success: true } },
                                   { jsonrpc: "2.0", id: 2, method: "shutdown" },
                                   { jsonrpc: "2.0", method: "exit" }
                                 ])

      expect(frames.map { |f| f[:id] }).to eq([1, 2])
    end
  end

  describe "notification vs request distinction" do
    it "writes no response for a notification without an `id`" do
      _server, frames = run_loop([
                                   { jsonrpc: "2.0", id: 1, method: "initialize", params: {} },
                                   { jsonrpc: "2.0", method: "initialized", params: {} },
                                   { jsonrpc: "2.0", id: 2, method: "shutdown" },
                                   { jsonrpc: "2.0", method: "exit" }
                                 ])

      # Three inbound: initialize (request), initialized (notif), shutdown (request), exit (notif). Two responses
      # expected.
      expect(frames.size).to eq(2)
      expect(frames.map { |f| f[:id] }).to eq([1, 2])
    end
  end

  # Issue #3493 — a reader thread reads ahead while a request runs, so a request queued behind a slow one can be
  # cancelled, and a position request whose document changed behind it answers ContentModified instead of running.
  describe "queued requests" do
    # Signals once the wrapped reader has read every inbound frame, so a slow request can hold the loop until the
    # messages behind it are queued: the order the specs below script is then the order the loop sees.
    let(:reader_wrapper) do
      Class.new do
        attr_reader :done

        def initialize(inner)
          @inner = inner
          @done = Thread::Queue.new
        end

        def read(&)
          @inner.read(&)
        ensure
          @done << true
        end
      end
    end

    let(:uri) { "file:///tmp/rigor_loop_cancel.rb" }
    let(:other_uri) { "file:///tmp/rigor_loop_other.rb" }

    # Answers with the buffer text it ran against, so a response shows which version it saw. It serves hover,
    # definition, prepareRename and rename.
    let(:text_provider_class) do
      Class.new do
        attr_reader :calls

        def initialize(buffer_table)
          @buffer_table = buffer_table
          @calls = []
        end

        def provide(uri:, line:, character:, **)
          @calls << [uri, line, character]
          { contents: { kind: "plaintext", value: @buffer_table[uri]&.bytes.to_s } }
        end
        alias_method :prepare, :provide
        alias_method :rename, :provide
      end
    end

    # A request that does not return until the reader has read every frame.
    let(:slow_provider_class) do
      Class.new do
        attr_accessor :gate

        # The gate opens once and stays open, so every slow request after the first returns at once.
        def provide(_uri)
          gate << gate.pop(timeout: 10) if gate
          []
        end
      end
    end
    let(:opening) do
      [
        { jsonrpc: "2.0", id: 1, method: "initialize", params: { capabilities: {} } },
        { jsonrpc: "2.0", method: "initialized", params: {} },
        did_open(uri, "a = 1\n")
      ]
    end
    let(:closing) do
      [{ jsonrpc: "2.0", id: 99, method: "shutdown" }, { jsonrpc: "2.0", method: "exit" }]
    end
    # Holds the server's first dispatch until the reader has read every frame, so a script with no slow request
    # (one sent before `initialize`) still reaches the loop in the scripted order.
    let(:first_dispatch_gate_class) do
      Class.new(SimpleDelegator) do
        attr_accessor :gate

        def dispatch(...)
          gate&.pop(timeout: 10)
          self.gate = nil
          __getobj__.dispatch(...)
        end
      end
    end

    def build_server
      buffer_table = Rigor::LanguageServer::BufferTable.new
      hover = text_provider_class.new(buffer_table)
      slow = slow_provider_class.new
      server = Rigor::LanguageServer::Server.new(
        buffer_table: buffer_table, hover_provider: hover, definition_provider: hover, rename_provider: hover,
        references_provider: hover, folding_range_provider: slow,
        log: ->(_) {}
      )
      [server, hover, slow]
    end

    def frames_bytes(messages)
      io = StringIO.new
      messages.each { |msg| write_frame(io, msg) }
      io.string
    end

    def run_scripted(messages, gated: true, gate_first_dispatch: false, out: StringIO.new)
      server, hover, slow = build_server
      reader = reader_wrapper.new(LanguageServer::Protocol::Transport::Io::Reader.new(StringIO.new(frames_bytes(messages))))
      slow.gate = reader.done if gated
      if gate_first_dispatch
        server = first_dispatch_gate_class.new(server)
        server.gate = reader.done
      end
      described_class.new(
        reader: reader, writer: LanguageServer::Protocol::Transport::Io::Writer.new(out), server: server
      ).run
      [out.string, hover]
    end

    # The loop as it was before #3493: one message read, dispatched and answered at a time.
    def run_serial(messages, out: StringIO.new)
      server, = build_server
      writer = LanguageServer::Protocol::Transport::Io::Writer.new(out)
      LanguageServer::Protocol::Transport::Io::Reader.new(StringIO.new(frames_bytes(messages))).read do |message|
        next if message[:method].nil?

        result = server.dispatch(message[:method], message[:params])
        unless message[:id].nil?
          if result.is_a?(Hash) && result.key?(:error)
            writer.write(id: message[:id], error: result[:error])
          else
            writer.write(id: message[:id], result: result)
          end
        end
        break if server.exited?
      end
      out.string
    end

    def did_open(doc_uri, text)
      { jsonrpc: "2.0", method: "textDocument/didOpen",
        params: { textDocument: { uri: doc_uri, languageId: "ruby", version: 1, text: text } } }
    end

    def did_change(doc_uri, version, text)
      { jsonrpc: "2.0", method: "textDocument/didChange",
        params: { textDocument: { uri: doc_uri, version: version }, contentChanges: [{ text: text }] } }
    end

    def hover(id, doc_uri)
      { jsonrpc: "2.0", id: id, method: "textDocument/hover",
        params: { textDocument: { uri: doc_uri }, position: { line: 0, character: 0 } } }
    end

    def slow(id, doc_uri)
      { jsonrpc: "2.0", id: id, method: "textDocument/foldingRange", params: { textDocument: { uri: doc_uri } } }
    end

    def cancel(id)
      { jsonrpc: "2.0", method: "$/cancelRequest", params: { id: id } }
    end

    it "answers RequestCancelled for a hover cancelled while it was queued behind a slow request, without running it" do
      bytes, hover_provider = run_scripted(opening + [slow(2, uri), hover(3, uri), cancel(3), hover(4, uri)] + closing)
      frames = read_frames(StringIO.new(bytes))

      expect(frames.map { |f| f[:id] }).to eq([1, 2, 3, 4, 99])
      expect(frames[2][:error]).to include(code: -32_800)
      expect(frames[3][:result][:contents][:value]).to eq("a = 1\n")
      expect(hover_provider.calls.size).to eq(1)
    end

    it "answers ContentModified for a hover with a didChange of its document queued behind it" do
      bytes, hover_provider = run_scripted(
        opening + [slow(2, uri), hover(3, uri), did_change(uri, 2, "b = 2\n"), hover(4, uri)] + closing
      )
      frames = read_frames(StringIO.new(bytes))

      expect(frames.map { |f| f[:id] }).to eq([1, 2, 3, 4, 99])
      expect(frames[2][:error]).to include(code: -32_801)
      # The didChange still applies, in order: the hover after it sees the new text.
      expect(frames[3][:result][:contents][:value]).to eq("b = 2\n")
      expect(hover_provider.calls.size).to eq(1)
    end

    # Issue #3561 — textDocument/definition is a position request.
    it "answers ContentModified for a definition with a didChange of its document queued behind it" do
      definition = { jsonrpc: "2.0", id: 3, method: "textDocument/definition",
                     params: { textDocument: { uri: uri }, position: { line: 0, character: 0 } } }
      bytes, provider = run_scripted(opening + [slow(2, uri), definition, did_change(uri, 2, "b = 2\n")] + closing)
      frames = read_frames(StringIO.new(bytes))

      expect(frames[2]).to include(id: 3)
      expect(frames[2][:error]).to include(code: -32_801)
      expect(provider.calls).to be_empty
    end

    # Issue #3565 — textDocument/prepareRename and textDocument/rename are position requests.
    %w[textDocument/prepareRename textDocument/rename].each do |method|
      it "answers ContentModified for a #{method} with a didChange of its document queued behind it" do
        request = { jsonrpc: "2.0", id: 3, method: method,
                    params: { textDocument: { uri: uri }, position: { line: 0, character: 0 }, newName: "b" } }
        bytes, provider = run_scripted(opening + [slow(2, uri), request, did_change(uri, 2, "b = 2\n")] + closing)
        frames = read_frames(StringIO.new(bytes))

        expect(frames[2]).to include(id: 3)
        expect(frames[2][:error]).to include(code: -32_801)
        expect(provider.calls).to be_empty
      end
    end

    # Issue #3567 (ADR-136 WD7) — textDocument/references reads every file that spells the name, so a didChange of
    # ANY document queued behind it makes its answer stale, where a position request minds its own document only.
    describe "a project request" do
      def references(id, doc_uri)
        { jsonrpc: "2.0", id: id, method: "textDocument/references",
          params: { textDocument: { uri: doc_uri }, position: { line: 0, character: 0 },
                    context: { includeDeclaration: false } } }
      end

      it "answers ContentModified for a references request with a didChange of another document queued behind it" do
        bytes, provider = run_scripted(
          opening + [did_open(other_uri, "c = 3\n"), slow(2, uri), references(3, uri),
                     did_change(other_uri, 2, "d = 4\n"), references(4, uri)] + closing
        )
        frames = read_frames(StringIO.new(bytes))

        expect(frames.map { |f| f[:id] }).to eq([1, 2, 3, 4, 99])
        expect(frames[2][:error]).to include(code: -32_801)
        expect(frames[3][:result][:contents][:value]).to eq("a = 1\n")
        expect(provider.calls.size).to eq(1)
      end

      it "answers ContentModified for a references request with a didChange of its own document queued behind it" do
        bytes, provider = run_scripted(opening + [slow(2, uri), references(3, uri), did_change(uri, 2, "b = 2\n")] +
                                         closing)
        frames = read_frames(StringIO.new(bytes))

        expect(frames[2][:error]).to include(code: -32_801)
        expect(provider.calls).to be_empty
      end
    end

    it "answers a hover whose queued didChange is for another document" do
      bytes, = run_scripted(
        opening + [did_open(other_uri, "c = 3\n"), slow(2, uri), hover(3, uri), did_change(other_uri, 2, "d = 4\n")] +
          closing
      )
      frames = read_frames(StringIO.new(bytes))

      expect(frames[2][:result][:contents][:value]).to eq("a = 1\n")
    end

    it "never cancels shutdown" do
      bytes, = run_scripted(opening + [slow(2, uri), { jsonrpc: "2.0", id: 3, method: "shutdown" }, cancel(3),
                                       { jsonrpc: "2.0", method: "exit" }])
      frames = read_frames(StringIO.new(bytes))

      expect(frames.last).to include(id: 3, result: nil)
    end

    it "answers a request outside the position requests although a didChange of its document is queued behind it" do
      bytes, = run_scripted(opening + [slow(2, uri), slow(3, uri), did_change(uri, 2, "b = 2\n")] + closing)
      frames = read_frames(StringIO.new(bytes))

      expect(frames[2]).to include(id: 3, result: [])
    end

    it "answers as before initialize, where nothing is cancelled or modified" do
      script = [
        { jsonrpc: "2.0", method: "initialized", params: {} },
        hover(2, uri), cancel(2), hover(3, uri), did_change(uri, 2, "b = 2\n"),
        { jsonrpc: "2.0", id: 1, method: "initialize", params: { capabilities: {} } }
      ] + closing

      expect(run_scripted(script, gated: false, gate_first_dispatch: true).first).to eq(run_serial(script))
    end

    it "answers a $/cancelRequest sent with an id as before, with MethodNotFound" do
      script = opening + [slow(2, uri),
                          { jsonrpc: "2.0", id: 7, method: "$/cancelRequest", params: { id: 2 } }] + closing
      frames = read_frames(StringIO.new(run_scripted(script).first))

      expect(frames.find { |f| f[:id] == 7 }[:error]).to include(code: -32_601)
      expect(run_scripted(script).first).to eq(run_serial(script))
    end

    it "leaves a $/cancelRequest whose params are not an object to the server, as before" do
      script = opening + [slow(2, uri), hover(3, uri), hover(4, uri),
                          { jsonrpc: "2.0", method: "$/cancelRequest", params: [4] }] + closing

      expect(run_scripted(script).first).to eq(run_serial(script))
    end

    it "leaves a position request whose textDocument is not an object to the server, as before" do
      completion = { jsonrpc: "2.0", id: 3, method: "textDocument/completion",
                     params: { textDocument: "not an object", position: { line: 0, character: 0 } } }
      script = opening + [slow(2, uri), completion, did_change(uri, 2, "b = 2\n")] + closing

      expect(run_scripted(script).first).to eq(run_serial(script))
    end

    it "skips a queued didChange whose textDocument is not an object, as before" do
      malformed = { jsonrpc: "2.0", method: "textDocument/didChange",
                    params: { textDocument: "not an object", contentChanges: [] } }
      script = opening + [slow(2, uri), hover(3, uri), malformed] + closing

      expect(run_scripted(script).first).to eq(run_serial(script))
    end

    # Guard: a Float id is never `eql?` to the Integer id a request is answered under, so this passes without the
    # Integer-or-String check too; it pins the answer, not the check.
    it "leaves a $/cancelRequest whose id is neither an Integer nor a String to the server, as before" do
      script = opening + [slow(2, uri), hover(3, uri),
                          { jsonrpc: "2.0", method: "$/cancelRequest", params: { id: 3.0 } }] +
               closing

      expect(run_scripted(script).first).to eq(run_serial(script))
    end

    it "leaves a position request whose params are not an object to the server, as before" do
      completion = { jsonrpc: "2.0", id: 3, method: "textDocument/completion", params: [uri] }
      script = opening + [slow(2, uri), completion, did_change(uri, 2, "b = 2\n")] + closing

      expect(run_scripted(script).first).to eq(run_serial(script))
    end

    it "answers a queued message that is not an object with InvalidRequest in its place, and goes on (#3521)" do
      bytes, = run_scripted(opening + [slow(2, uri), hover(3, uri), [1], cancel(99)] + closing)
      frames = read_frames(StringIO.new(bytes))

      expect(frames.map { |f| f[:id] }).to eq([1, 2, 3, nil, 99])
      expect(frames[3][:error][:code]).to eq(Rigor::LanguageServer::Server::ERROR_INVALID_REQUEST)
    end

    it "answers a request while the client keeps its end open" do
      in_r, in_w = IO.pipe
      out_r, out_w = IO.pipe
      server, = build_server
      runner = Thread.new do
        described_class.new(
          reader: LanguageServer::Protocol::Transport::Io::Reader.new(in_r),
          writer: LanguageServer::Protocol::Transport::Io::Writer.new(out_w), server: server
        ).run
      end
      write_frame(in_w, { jsonrpc: "2.0", id: 1, method: "initialize", params: { capabilities: {} } })

      ready = out_r.wait_readable(10)
      in_w.close
      runner.join(10)
      expect(ready).not_to be_nil
    ensure
      [in_r, in_w, out_r, out_w].each { |io| io.close unless io.closed? }
    end

    it "gives byte-identical responses to a serial loop when nothing is cancelled or modified" do
      script = opening + [
        did_change(uri, 2, "a = 2\n"), did_open(other_uri, "x = 1\n"), hover(2, uri), slow(3, uri),
        hover(4, other_uri), cancel(42),
        { jsonrpc: "2.0", method: "textDocument/didClose", params: { textDocument: { uri: other_uri } } },
        hover(5, uri), hover(6, other_uri)
      ] + closing

      expect(run_scripted(script, gated: false).first).to eq(run_serial(script))
    end
  end

  # Issue #3521: each script drives `rigor lsp`'s reader and loop over bytes a client could send; the session answers
  # the malformed message and serves the shutdown after it.
  describe "malformed input" do
    let(:hover_provider) do
      Class.new do
        def provide(uri:, line:, character:, **) = { contents: "#{uri}:#{line}:#{character}" }
      end.new
    end
    let(:logged) { [] }
    # Raises from the `didOpen` publish, so a notification's handler raises.
    let(:publisher) do
      Class.new do
        def announce_config_warnings(*) = nil
        def cancel_pending(*) = nil
        def publish_for(_uri) = raise(ArgumentError, "publish boom")
      end.new
    end

    def frame(payload)
      body = JSON.generate(payload)
      "Content-Length: #{body.bytesize}\r\n\r\n#{body}"
    end

    def serve(middle)
      opening = frame({ jsonrpc: "2.0", id: 1, method: "initialize", params: { capabilities: {} } }) +
                frame({ jsonrpc: "2.0", method: "initialized", params: {} })
      closing = frame({ jsonrpc: "2.0", id: 99, method: "shutdown" }) + frame({ jsonrpc: "2.0", method: "exit" })
      out = StringIO.new
      server = Rigor::LanguageServer::Server.new(hover_provider: hover_provider, completion_provider: hover_provider,
                                                 publisher: publisher, log: ->(_) {})
      reader = Rigor::LanguageServer::FrameReader.new(StringIO.new(opening + middle + closing), log: ->(_) {})
      described_class.new(reader: reader, writer: LanguageServer::Protocol::Transport::Io::Writer.new(out),
                          server: server, log: ->(line) { logged << line }).run
      [server, read_frames(StringIO.new(out.string))]
    end

    def hover(id, document)
      frame({ jsonrpc: "2.0", id: id, method: "textDocument/hover",
              params: { textDocument: document, position: { line: 0, character: 0 } } })
    end

    it "answers InvalidParams for a hover whose textDocument is not an object, and serves the next hover" do
      server, frames = serve(hover(3, "x") + hover(4, ["x"]) + hover(5, { uri: "file:///a.rb" }))

      expect(frames.map { |f| [f[:id], f.dig(:error, :code)] })
        .to eq([[1, nil], [3, -32_602], [4, -32_602], [5, nil], [99, nil]])
      expect(frames[3][:result]).to eq(contents: "file:///a.rb:0:0")
      expect(server.exit_code).to eq(0)
    end

    it "drops a didChange whose params are not an object, writing nothing for it" do
      server, frames = serve(frame({ jsonrpc: "2.0", method: "textDocument/didChange", params: [1] }))

      expect(frames.map { |f| f[:id] }).to eq([1, 99])
      expect(server.exit_code).to eq(0)
    end

    it "answers ParseError for a frame without Content-Length and resynchronises at the next frame" do
      server, frames = serve("Bogus: 1\r\n\r\n{}")

      expect(frames.map { |f| [f[:id], f.dig(:error, :code)] }).to eq([[1, nil], [nil, -32_700], [99, nil]])
      expect(server.exit_code).to eq(0)
    end

    it "answers the requests after a body shorter than its Content-Length" do
      short = JSON.generate({ jsonrpc: "2.0", id: 2, method: "textDocument/hover",
                              params: { textDocument: { uri: "file:///a.rb" }, position: { line: 0, character: 0 } } })
      _, frames = serve("Content-Length: #{short.bytesize - 1}\r\n\r\n#{short}" +
                        hover(3, { uri: "file:///a.rb" }) + hover(4, { uri: "file:///a.rb" }))

      expect(frames.map { |f| f[:id] }).to include(3, 4, 99)
    end

    it "answers ParseError for a framed body that is not JSON, and goes on" do
      server, frames = serve("Content-Length: 4\r\n\r\n{NOT")

      expect(frames.map { |f| [f[:id], f.dig(:error, :code)] }).to eq([[1, nil], [nil, -32_700], [99, nil]])
      expect(server.exit_code).to eq(0)
    end

    it "ends cleanly at a body cut short by end of input" do
      initialize = frame({ jsonrpc: "2.0", id: 1, method: "initialize", params: {} })
      reader = Rigor::LanguageServer::FrameReader.new(
        StringIO.new("#{initialize}Content-Length: 100\r\n\r\n{\"a\":1"), log: ->(_) {}
      )
      out = StringIO.new
      described_class.new(reader: reader, writer: LanguageServer::Protocol::Transport::Io::Writer.new(out),
                          server: Rigor::LanguageServer::Server.new).run

      expect(read_frames(StringIO.new(out.string)).map { |f| f[:id] }).to eq([1])
    end

    it "answers InternalError for a request whose handler raises, logs it, and serves the next request" do
      completion = frame({ jsonrpc: "2.0", id: 3, method: "textDocument/completion",
                           params: { textDocument: { uri: "file:///a.rb" }, position: { line: 0, character: 0 },
                                     context: "x" } })
      server, frames = serve(completion + hover(4, { uri: "file:///a.rb" }))

      expect(frames.map { |f| [f[:id], f.dig(:error, :code)] }).to eq([[1, nil], [3, -32_603], [4, nil], [99, nil]])
      expect(logged).to contain_exactly(a_string_starting_with("textDocument/completion raised TypeError"))
      expect(server.exit_code).to eq(0)
    end

    it "logs and drops a notification whose handler raises, writing nothing for it" do
      did_open = frame({ jsonrpc: "2.0", method: "textDocument/didOpen",
                         params: { textDocument: { uri: "file:///a.rb", languageId: "ruby", version: 1, text: "" } } })
      server, frames = serve(did_open + hover(3, { uri: "file:///a.rb" }))

      expect(frames.map { |f| f[:id] }).to eq([1, 3, 99])
      expect(logged).to contain_exactly(a_string_starting_with("textDocument/didOpen raised ArgumentError: publish"))
      expect(server.exit_code).to eq(0)
    end

    it "lets an exception that is not a StandardError, such as Interrupt, end the loop" do
      server = Rigor::LanguageServer::Server.new(log: ->(_) {})
      allow(server).to receive(:dispatch).and_raise(Interrupt)
      reader = Rigor::LanguageServer::FrameReader.new(
        StringIO.new(frame({ jsonrpc: "2.0", id: 1, method: "initialize", params: {} })), log: ->(_) {}
      )
      runner = described_class.new(reader: reader, writer: LanguageServer::Protocol::Transport::Io::Writer.new(StringIO.new),
                                   server: server, log: ->(_) {})

      expect { runner.run }.to raise_error(Interrupt)
    end

    it "answers InvalidRequest for an object that is neither a request, a notification nor a response" do
      _, frames = serve(frame({}) + frame({ jsonrpc: "2.0", id: 5 }) +
                        frame({ jsonrpc: "2.0", id: { a: 1 }, method: "textDocument/hover", params: {} }) +
                        frame({ jsonrpc: "2.0", id: [1], method: "shutdown" }) +
                        frame({ jsonrpc: "2.0", id: "rigor-7", result: nil }))

      expect(frames.map { |f| [f[:id], f.dig(:error, :code)] })
        .to eq([[1, nil], [nil, -32_600], [5, -32_600], [nil, -32_600], [nil, -32_600], [99, nil]])
    end

    it "raises what ended the reader, even an exception that is not a StandardError, instead of waiting for it" do
      reader = Class.new do
        def read = raise(NoMemoryError, "failed to allocate memory")
      end.new
      runner = described_class.new(reader: reader, writer: LanguageServer::Protocol::Transport::Io::Writer.new(StringIO.new),
                                   server: Rigor::LanguageServer::Server.new(log: ->(_) {}), log: ->(_) {})
      thread = Thread.new { runner.run }
      thread.report_on_exception = false

      expect { thread.join(10) }.to raise_error(NoMemoryError)
    ensure
      thread&.kill
    end
  end
end
