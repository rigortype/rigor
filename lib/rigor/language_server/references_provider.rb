# frozen_string_literal: true

require "digest"

require_relative "uri"
require_relative "buffer_resolution"
require_relative "line_index"
require_relative "../references/ledger"
require_relative "../reflection/definition_sites"

module Rigor
  module LanguageServer
    # Issue #3567 (ADR-136 R3) — answers `textDocument/references` from the name ledger ({References::Ledger}): the
    # rows bound to the family of the definer under the cursor, plus its definers on `includeDeclaration`.
    #
    # The answer is partial and says so. A row that is not bound (a `Dynamic` receiver, an unknown `self`, a lookup
    # the tables do not close, a mention that is no call) is never in it; when any is left out, or a file the scan
    # could not classify spells the name, one `window/showMessage` per symbol and world token counts them, and every
    # request lists them in `window/logMessage`.
    #
    # The world is the request's buffer and the disk (ADR-124 WD2): an open document other than the request's whose
    # buffer differs from its file is not read, and its rows are `world.unsaved`.
    #
    # The contract is `docs/internal-spec/language-server.md` § "References".
    class ReferencesProvider
      include BufferResolution

      # `window/showMessage` / `window/logMessage` types (LSP `MessageType`).
      MESSAGE_INFO = 3
      MESSAGE_LOG = 4

      # How many Ruby files' mixin scans the provider keeps across requests, keyed by content digest.
      MIXIN_MEMO_LIMIT = 50_000

      # Seconds from the request's start past which it types no file but the cursor's: the files left untyped keep their
      # call rows out as `world.incomplete`, so a name every file spells (`to_s`) answers in seconds rather than
      # minutes. Building the request's context (its fold view, where a cold or reset world builds its RBS environment
      # and walks the project's files, and its mixin scan) is not counted, and neither is building an RBS definition
      # the loader had not built before (#3723).
      TYPING_DEADLINE = 2.0

      # One request's ledger, for a reader that prints every row (`rigor references`, ADR-142). `reason` is the reason
      # no definer is named, and `ledger` is then nil. `root` is the corpus root the ledger's paths are relative to,
      # and `bytes_of` answers the bytes a row's file was read as.
      Found = Data.define(:reason, :ledger, :root, :bytes_of)

      # @param log — receives one line per `null` answer, as the definition provider's does.
      def initialize(buffer_table:, project_context:, log: ->(message) { warn "rigor-lsp: #{message}" })
        @buffer_table = buffer_table
        @project_context = project_context
        @log = log
        @mixin_memo = {}
        @shown_token = nil
        @shown = Set.new
      end

      # @param include_declaration — `context.includeDeclaration`.
      # @param notify — `notify.call(method, params)` sends a notification to the client.
      # @return an Array of LSP `Location`s, or nil.
      def provide(uri:, line:, character:, include_declaration: false, notify: ->(_method, _params) {})
        reason, request, cursor, ledger = read_at(uri, line, character, TYPING_DEADLINE)
        return refuse(reason, uri, notify) if reason

        report(request, ledger, cursor.seeds, notify)
        locations(request, ledger, include_declaration)
      end

      # The ledger the cursor at `line` and `character` of the open document `uri` asks for, with no refusal logged
      # and no notification sent.
      #
      # @param deadline — seconds past the request's start after which no further file is typed, or nil for no limit.
      # @return a {Found}.
      def ledger_at(uri:, line:, character:, deadline: nil)
        reason, request, _cursor, ledger = read_at(uri, line, character, deadline)
        found(reason, request, ledger)
      end

      # The ledger of the method `name` as the class `class_name` answers it on `side` (`:instance` or `:singleton`),
      # read from the files on disk. Where the lookup finds a project `def`, the family is seeded from that definer's
      # owner and side, as a cursor on the `def` is; a name no `def` defines is seeded as a call at that class would
      # be, and refuses where that would.
      #
      # @return a {Found}.
      def ledger_for_method(class_name:, name:, side:, deadline: nil)
        return found(:no_target, nil, nil) unless References::BoundaryScan::NAME.match?(name.to_s.b)

        request = Request.new(self, nil, nil, nil, deadline)
        request.scan_name(name.to_sym)
        reader = References::Ledger.new(scan: request.scan, context: request.context)
        cursor = reader.definer_cursor(class_name, side)
        return found(cursor.reason, nil, nil) if cursor.reason

        found(nil, request, reader.build(cursor.seeds))
      end

      # @api private — the parts of a request {Request} reads.
      attr_reader :buffer_table, :project_context, :mixin_memo

      private

      # `[reason]` for a cursor that names no definer, else `[nil, request, cursor, ledger]`.
      def read_at(uri, line, character, deadline)
        path, entry = buffer_for(uri)
        return [:buffer_unsynced] if entry.nil?
        return [:syntax_error] unless parses_cleanly?(path, entry)

        request = Request.new(self, path, entry, uri, deadline)
        return [:outside_project] if request.rel.nil?

        offset = LineIndex.new(entry.bytes).offset(line, character)
        row = offset && request.row_at(offset)
        return [:no_target] if row.nil?

        reader = References::Ledger.new(scan: request.scan, context: request.context)
        cursor = reader.cursor(row)
        return [cursor.reason] if cursor.reason

        [nil, request, cursor, reader.build(cursor.seeds)]
      end

      def found(reason, request, ledger)
        Found.new(reason: reason&.to_sym, ledger: ledger, root: request&.root,
                  bytes_of: request&.method(:file_bytes))
      end

      def locations(request, ledger, include_declaration)
        rows = ledger.bound_rows.reject { |row| row.shape == :def && !include_declaration }
        rows.sort_by { |row| [row.path, row.range.begin] }.map { |row| request.location(row) }
      end

      # The rows left out, and the files the scan could not classify, as one `logMessage` per request and one
      # `showMessage` per family and world token: a repeated request in the same world says nothing new, even where the
      # typing deadline cut it short at another file. The log and the answer stay labelled each time.
      def report(request, ledger, seeds, notify)
        files = ledger.unclassified_files
        left = ledger.rows.select { |row| row.verdict == :unresolved && !files.include?(row.path) }
        return if left.empty? && files.empty?

        symbol = seeds.map { |owner, side| Reflection::SymbolId.new(owner: owner, name: ledger.name, side: side).to_s }
                      .sort.join(", ")
        notify.call("window/logMessage", { type: MESSAGE_LOG, message: log_lines(request, symbol, left, files) })
        return unless first_showing?(symbol)

        notify.call("window/showMessage", { type: MESSAGE_INFO, message: summary(ledger, symbol, left, files) })
      end

      def first_showing?(key)
        token = @project_context.world_token
        @shown.clear unless token == @shown_token
        @shown_token = token
        !@shown.add?(key).nil?
      end

      def summary(ledger, symbol, left, files)
        shown = ledger.bound_rows.count { |row| row.shape != :def }
        parts = ["Rigor: #{shown} #{shown == 1 ? 'reference' : 'references'} to #{symbol}"]
        parts << left_out(ledger, left) unless left.empty?
        parts << "#{files.size} unclassified #{files.size == 1 ? 'file mentions' : 'files mention'} the name" \
          unless files.empty?
        "#{parts.join('; ')}. The output log lists them."
      end

      def left_out(ledger, left)
        untyped = ledger.untyped_receivers
        cut = left.select { |row| row.reason == "world.incomplete" }.map(&:path).uniq.size
        notes = []
        notes << "#{untyped} on an untyped receiver" if untyped.positive?
        notes << "the #{TYPING_DEADLINE} s typing deadline left #{cut} #{cut == 1 ? 'file' : 'files'} untyped" \
          if cut.positive?
        "#{left.size} unresolved #{left.size == 1 ? 'site is' : 'sites are'} not shown" \
          "#{" (#{notes.join('; ')})" unless notes.empty?}"
      end

      def log_lines(request, symbol, left, files)
        lines = ["references to #{symbol}: #{left.size} unresolved, #{files.size} unclassified file(s)"]
        left.each do |row|
          position = request.position(row)
          lines << "  #{row.path}:#{position[:line] + 1}:#{position[:character] + 1} #{row.shape} #{row.reason}"
        end
        files.each { |file| lines << "  #{file} (unclassified file)" }
        lines.join("\n")
      end

      def refuse(reason, uri, notify)
        @log.call("references: null (#{reason}) for #{uri}")
        notify.call("window/showMessage", { type: MESSAGE_INFO, message: "Rigor: no references here (#{reason})." })
        nil
      end

      # One request's world: the corpus under the project root, read as the request's buffer and the disk, the
      # request's fold view and the context the ledger reads.
      class Request
        attr_reader :uri, :rel, :scan, :root

        # `path`, `entry` and `uri` are nil for a request that reads no open document: every file is the disk's.
        def initialize(provider, path, entry, uri, deadline)
          @provider = provider
          @path = path && real(path)
          @entry = entry
          @uri = uri
          @deadline = deadline
          @root = real(provider.project_context.configuration.exclude_base)
          @rel = @path && relative(@path)
          @started = clock
        end

        def scan_name(name) = (@scan = scanner.scan(name))

        def file_bytes(rel) = bytes_of(rel)

        def scanner
          @scanner ||= References::OccurrenceScan.new(@root, ruby_version: ruby_version, source: method(:buffer_bytes))
        end

        # The row of the ledger's scan whose token holds `offset`, a token's end included.
        def row_at(offset)
          name = named_at(@provider.project_context.parse_for(@path, @entry).value, offset)
          return nil if name.nil? || !References::BoundaryScan::NAME.match?(name.to_s.b)

          @scan = scanner.scan(name)
          @scan.rows.find do |row|
            row.path == @rel && row.range.begin <= offset && offset <= row.range.end && row.verdict.nil?
          end
        end

        # Issue #3723 — the typing clock skips what the context's parts take to build: the fold view, where a cold or
        # reset world builds its RBS environment and walks every project file once, and the mixin scan of every Ruby
        # file, which a cold memo runs once. A warm request builds them in hundredths of a second. The definition
        # builds the clock skips after that are counted from here, so none is subtracted twice.
        def context
          @context ||= begin
            began = clock
            parts = { scope: view.scope, sites: sites, mixins: mixins, unsaved: unsaved }
            @started += clock - began
            loader = parts[:scope].environment.rbs_loader
            builds_before = loader&.definition_build_seconds || 0.0
            untimed = -> { (loader&.definition_build_seconds || 0.0) - builds_before }
            timing = { typing_deadline: @deadline, typing_started_at: @started, untimed: untimed }
            References::Ledger::Context.new(**parts, **timing, fold_path: ->(rel) { fold_paths[rel] },
                                                               bytes_of: method(:bytes_of), ruby_version: ruby_version,
                                                               cursor_rel: @rel)
          end
        end

        def location(row)
          { uri: uri_of(row.path), range: { start: position(row), end: position(row, row.range.end) } }
        end

        def position(row, offset = row.range.begin) = line_index(row.path).position(offset)

        private

        # The method name a `def` or a call spells at `offset`, read from the innermost such node whose name token
        # holds it; nil for any other position.
        def named_at(node, offset)
          found = nil
          node.compact_child_nodes.each do |child|
            location = child.location
            next unless offset.between?(location.start_offset, location.end_offset)

            found = named_at(child, offset)
            break if found
          end
          found || name_token(node, offset)
        end

        def name_token(node, offset)
          case node
          when Prism::DefNode then node.name if on?(node.name_loc, offset)
          when Prism::CallNode, Prism::CallOperatorWriteNode, Prism::CallOrWriteNode, Prism::CallAndWriteNode,
               Prism::CallTargetNode
            node.name if on?(node.message_loc, offset)
          end
        end

        def on?(location, offset) = !location.nil? && location.start_offset <= offset && offset <= location.end_offset

        def ruby_version = @provider.project_context.configuration.target_ruby

        def view
          @view ||= if @entry
                      @provider.project_context.fold_view_for(path: @path, bytes: @entry.bytes)
                    else
                      @provider.project_context.disk_fold_view
                    end
        end

        def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)

        def sites = (@sites ||= Reflection::DefinitionSites.for_fold(view.fold, source: method(:fold_bytes)))

        # The corpus path of each file the fold read, mapped to the path the fold read it under.
        def fold_paths
          @fold_paths ||= view.fold.bundles.keys.to_h { |key| [relative(real(File.expand_path(key, @root))), key] }
        end

        # The bytes the scan reads a corpus file as: the request's buffer for its own file, else nil (the disk).
        def buffer_bytes(rel) = @entry && rel == @rel ? @entry.bytes : nil

        def bytes_of(rel) = (@bytes ||= {})[rel] ||= buffer_bytes(rel)&.b || File.binread(File.join(@root, rel))

        # The fold reads the request's buffer under its own path and every other file from disk.
        def fold_bytes(path)
          rel = relative(real(File.expand_path(path, @root)))
          rel ? bytes_of(rel) : File.read(path)
        rescue SystemCallError
          nil
        end

        def mixins
          memo = @provider.mixin_memo
          memo.clear if memo.size > MIXIN_MEMO_LIMIT
          found = []
          scanner.each_ruby_file do |_rel, bytes|
            found << (memo[Digest::SHA256.digest(bytes)] ||= References::MixinScan.scan(bytes,
                                                                                        ruby_version: ruby_version))
          end
          found
        end

        # The open documents other than the request's whose buffer is not their file's bytes.
        def unsaved
          table = @provider.buffer_table
          table.uris.each_with_object(Set.new) do |uri, found|
            path = Uri.to_path(uri)
            rel = path && relative(real(path))
            next if rel.nil? || rel == @rel

            entry = table[uri]
            found << rel if table.desynchronized?(uri) || entry.nil? || !same_bytes?(rel, entry.bytes)
          end
        end

        def same_bytes?(rel, bytes)
          File.binread(File.join(@root, rel)) == bytes.b
        rescue SystemCallError
          false
        end

        def uri_of(rel) = rel == @rel ? @uri : Uri.from_path(File.join(@root, rel))

        def line_index(rel)
          (@indexes ||= {})[rel] ||= LineIndex.new(bytes_of(rel), skip_bom: rel != @rel)
        end

        # A path with its symlinks resolved where it exists, so a buffer's path and the root compare.
        def real(path)
          File.realpath(path)
        rescue SystemCallError
          File.expand_path(path)
        end

        def relative(path)
          return nil unless path.start_with?("#{@root}/")

          path.delete_prefix("#{@root}/")
        end
      end
      private_constant :Request
    end
  end
end
