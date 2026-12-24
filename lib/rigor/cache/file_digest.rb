# frozen_string_literal: true

require "digest"

require_relative "../typing_state"

module Rigor
  module Cache
    # Per-run content-digest memo AND the ADR-87 stat-then-digest freshness choke point. Within a single
    # `Rigor::Analysis::Runner#run`, the same absolute path is SHA-256'd at most once — across every descriptor
    # that digests files: the run-diagnostics dependency descriptor ({Runner#analyzed_file_entries}), the
    # ADR-45 {Descriptor#fresh?} validation of that descriptor, the RBS signature tree
    # ({RbsDescriptor.file_entries}), and every plugin producer's `watch:`-glob validation
    # ({Descriptor::GlobEntry}). Those sets overlap heavily (an analyzed file is often also inside a plugin's
    # watch glob; the RBS tree is digested by both the runner and the RBS producers), so the memo removes the
    # redundant re-hashing that dominates warm-hit validation.
    #
    # ADR-87 WD1 layers a stat tier ON TOP of the memo: a `:stat` {Descriptor::FileEntry} packs a
    # `(digest, size, mtime_ns, ctime_ns, inode)` tuple plus the run's recording instant, and {.stat_fresh?}
    # validates it by stat-ing the file first and only falling back to {.hexdigest} (this memo) when the tuple
    # moved or the racy window fires. On a true null build an unchanged file is a single `File::Stat` call and
    # zero SHA-256 bytes. The SHA-256 digest remains the sole change AUTHORITY — the stat tier only decides
    # whether the digest needs recomputing.
    #
    # Soundness: the memo + recording-instant + strict flag are process-local (a per-thread {TypingState}
    # Frame, so Ractor-safe and never crossing a fork boundary), never persisted to disk, and scoped to exactly one
    # run via {.with_run} (which installs a fresh table and restores the previous one on exit — a second run, or a run
    # that re-reads a file the user edited between runs, gets a clean table). Within a single run the analyzer
    # already assumes the filesystem is stable — {Descriptor#fresh?} validates the whole dependency set against
    # the live tree in one pass and never re-checks mid-run — so caching a coherent per-run snapshot changes
    # nothing about what a run observes. Outside a run scope (no active table) every call digests directly,
    # identical to a bare `Digest::SHA256.file`.
    module FileDigest
      # One run's state: the digest table, the stat table, the recording instant and the strict flag, installed
      # together by {.with_run}.
      Run = Data.define(:digests, :stats, :instant, :strict)
      private_constant :Run

      # ADR-129 WD1 — a Frame: {.with_run} installs the run and restores the previous one on the way out, and whether
      # one is installed changes answers (outside a run every call digests or stats directly, the recording instant
      # is the moment of the call, and validation is not strict). The installed {Run} is frozen; its two tables are
      # extensional caches its owner fills in place without a touch (Memos by kind, whose entry is fixed once
      # written): `digests` is keyed on the path and reads the file's bytes, `stats` is keyed on the path and reads
      # its `File::Stat`, both under the run's premise that the filesystem is stable. The instant and the flag are
      # read at install time.
      RUN = TypingState.frame(
        :file_digest_run,
        memos: %i[digests stats],
        reason: "installed per run by with_run; the digest and stat tables are extensional caches keyed on the path, " \
                "filled in place, both reading the filesystem under the run's stable-filesystem premise, and the " \
                "recording instant and strict flag are fixed at install",
        # G1′: the run wraps the typing of every file, but the digest and stat lookups are the cache layer's, made while
        # the RBS environment is prepared and its producers fetched, before anything types (#2883).
        typing_never_reads: true
      )
      private_constant :RUN

      # Set in the environment to force the strict digest-always validation path for a single run, regardless
      # of the `cache.validation` config setting (the env wins). The escape hatch for a filesystem whose stat
      # tuples cannot be trusted (a coarse-timestamp mount, a restored-from-backup tree).
      STRICT_ENV = "RIGOR_STRICT_VALIDATION"

      # Runs `block` with a fresh per-run digest table installed, restoring whatever table was active before
      # (nil on the normal top-level run; a parent table only if a run were somehow nested). Always restores,
      # even on a raise, so a failed run never leaks its table into the next one. The recording instant is
      # captured at run start — a file whose recorded mtime is not strictly older than it is treated as racy
      # (always re-hashed), catching a file edited during the analysis window. `strict:` forces the
      # digest-always path for `cache.validation: digest`.
      def self.with_run(strict: false, &)
        run = Run.new(digests: {}, stats: {}, instant: now_ns, strict: strict)
        TypingState.current.with(RUN, run, &)
      end

      # The SHA-256 hex digest of `path`'s current content. Served from the active per-run table when one is
      # installed (computing + storing it on first request for that path), otherwise computed directly. A
      # read failure (missing / unreadable file) propagates exactly as `Digest::SHA256.file` would and is NOT
      # memoised, so a caller's own rescue path is unchanged.
      def self.hexdigest(path)
        run = TypingState.current[RUN]
        return Digest::SHA256.file(path).hexdigest if run.nil?

        run.digests[path] ||= Digest::SHA256.file(path).hexdigest
      end

      # @return whether digest-always validation is forced for this run. The env var wins over the
      #   run-scoped config flag so an operator can bypass the stat tier without editing `.rigor.yml`.
      def self.strict_validation?
        return true if ENV[STRICT_ENV] == "1"

        TypingState.current[RUN]&.strict == true
      end

      # ADR-87 WD1 — packs the `:stat` FileEntry value: `"<digest> <size> <mtime_ns> <ctime_ns> <inode>
      # <recording_instant_ns>"`. The digest is supplied by the caller (already computed via {.hexdigest} or
      # from in-memory content). Returns nil when the file cannot be stat-ed (a race between the digest and the
      # stat), so the caller can fall back to a plain `:digest` entry.
      def self.pack_stat(path, digest)
        st = File.stat(path)
        "#{digest} #{st.size} #{ns(st.mtime)} #{ns(st.ctime)} #{st.ino} #{recording_instant_ns}"
      rescue SystemCallError
        nil
      end

      # ADR-87 WD1 — validates a `:stat` FileEntry value against the live filesystem. Stats the file first;
      # when the `(size, mtime_ns, ctime_ns, inode)` tuple is unchanged AND the entry is not racy, the file is
      # fresh with zero bytes hashed. When the tuple moved or the entry is racy, the recorded digest is the
      # authority: the file is re-hashed and fresh iff the digest still matches (a touch — a moved stat over
      # identical content — therefore validates as fresh). Any stat failure (missing / unreadable file) raises
      # and the caller reads it as stale. In strict mode the stat tier is skipped entirely.
      def self.stat_fresh?(path, packed)
        parsed = parse_stat(packed)
        return false if parsed.nil?

        digest = parsed[0]
        return hexdigest(path) == digest if strict_validation?

        st = validation_stat(path)
        return true if !racy?(parsed) && tuple_matches?(st, parsed)

        hexdigest(path) == digest
      end

      # @return whether a run ({.with_run}) is installed on the calling fiber. A holder that outlives one call (the
      #   language server's position-index cache, ADR-134 WD7) packs and validates only inside a run: outside one the
      #   recording instant is the moment of the pack, taken after the bytes were read, which the racy rule cannot use.
      def self.run?
        !TypingState.current[RUN].nil?
      end

      # ADR-134 WD7 — {.pack_stat}'s fields as a frozen Array, `[digest, size, mtime_ns, ctime_ns, inode,
      # recording_instant_ns]`, for a holder that keeps a file's stat pack in memory across runs and validates it on
      # every one: the packed String costs a parse per validation. nil when the file cannot be stat-ed.
      def self.stat_record(path, digest)
        st = File.stat(path)
        [digest, st.size, ns(st.mtime), ns(st.ctime), st.ino, recording_instant_ns].freeze
      rescue SystemCallError
        nil
      end

      # ADR-134 WD7 — {.stat_fresh?} for a held {.stat_record}: the record to hold from now on, or nil when `path`'s
      # bytes no longer match the recorded digest (or cannot be read). A record whose tuple still matches and is not
      # racy comes back as the same object, with zero bytes hashed. One whose tuple moved or is racy, but whose file
      # still hashes to the recorded digest, comes back re-recorded against the current stat and this run's recording
      # instant, so the next run validates it with one `File::Stat` again; when that stat fails the old record is
      # kept and re-hashes next time. In strict mode the file is always hashed and the record returned as it is.
      #
      # The digest is the run's memoised one, as it is where a run first packs a file it digested: a write landing
      # after that read and before the new record carries an mtime at or after the run's recording instant, so the
      # record is racy and re-hashes in the next run.
      def self.revalidated_record(path, record)
        strict = strict_validation?
        return record if !strict && !racy?(record) && tuple_matches?(validation_stat(path), record)
        return nil unless hexdigest(path) == record[0]

        strict ? record : (stat_record(path, record[0]) || record)
      rescue SystemCallError
        nil
      end

      # The content digest a {.stat_record} holds.
      def self.record_digest(record) = record[0]

      # Whether the mtime a {.stat_record} holds is a whole second: what a filesystem with coarse timestamps records,
      # and what the racy rule cannot order against the recording instant (#1586).
      def self.record_whole_second?(record) = whole_second?(record[2])

      # The same rule for a holder that keeps a time in nanoseconds ({.ns_of}) rather than a record.
      def self.whole_second?(time_ns) = (time_ns % 1_000_000_000).zero?

      # The same rule for a packed `:stat` entry ({.pack_stat}); false when it is not well-formed.
      def self.packed_whole_second?(packed)
        parsed = parse_stat(packed)
        !parsed.nil? && record_whole_second?(parsed)
      end

      # ADR-45 WD2 (#1507) — `packed` re-packed against `path`'s current stat, for a writer about to record it
      # again: when the tuple moved (a `touch`, a checkout) or the entry is racy, but the file still hashes to the
      # recorded digest, the new pack carries the current tuple and this run's recording instant, so the next
      # validation is one `File::Stat` again rather than a re-hash every time.
      #
      # The hash is taken fresh, never from the per-run memo: a memoised digest describes the bytes as they were
      # when change detection read them, and pairing it with a later stat would vouch for bytes written since. And
      # the re-pack is kept only when the tuple it packed, taken after the hash, is the one taken before it: a
      # write landing while the file is hashed moves the change time, and leaves `packed` as it was.
      #
      # `packed` comes back unchanged when its tuple still matches and it is not racy, and whenever the bytes no
      # longer match the digest: a row that must stay stale is never refreshed into a fresh one. nil when `packed`
      # is not a stat pack. A stat failure (the file is gone) returns `packed` unchanged, which then validates as
      # stale.
      def self.refresh_stat(path, packed)
        parsed = parse_stat(packed)
        return nil if parsed.nil?

        before = File.stat(path)
        return packed if !racy?(parsed) && tuple_matches?(before, parsed)
        return packed unless Digest::SHA256.file(path).hexdigest == parsed[0]

        repacked = pack_stat(path, parsed[0])
        repacked && tuple_matches?(before, parse_stat(repacked)) ? repacked : packed
      rescue SystemCallError
        packed
      end

      # The content-digest field of a packed `:stat` entry ({.pack_stat}); nil when the entry is absent or not
      # well-formed. Exposed for the caller that must compare the recorded digest against bytes it hashes
      # itself rather than against the file on disk — the incremental session's editor-mode freshness check,
      # whose authority is the editor's buffer.
      def self.content_digest(packed)
        parse_stat(packed)&.first
      end

      # The VALIDATION-side stat, served from the per-run table when one is installed — a collecting run
      # validates the effects entry and the diagnostics entry against the same ~thousands-of-files
      # dependency descriptor, and the second pass is pure repetition under the run's own stable-filesystem
      # premise (see the module doc). The RECORDING side ({.pack_stat}) deliberately keeps its direct
      # `File.stat`: it packs the tuple a *future* run validates, after the content was read, and must
      # describe that moment rather than an earlier probe's. A stat failure propagates un-memoised, exactly
      # as {.hexdigest} treats a read failure.
      def self.validation_stat(path)
        run = TypingState.current[RUN]
        return File.stat(path) if run.nil?

        run.stats[path] ||= File.stat(path)
      end

      def self.recording_instant_ns
        TypingState.current[RUN]&.instant || now_ns
      end

      # value layout: [digest, size, mtime_ns, ctime_ns, inode, recording_instant_ns]
      def self.parse_stat(packed)
        parts = packed.to_s.split
        return nil unless parts.size == 6

        [parts[0], *parts[1..].map { |n| Integer(n, 10) }]
      rescue ArgumentError
        nil
      end
      private_class_method :parse_stat

      def self.tuple_matches?(stat, parsed)
        stat.size == parsed[1] && ns(stat.mtime) == parsed[2] &&
          ns(stat.ctime) == parsed[3] && stat.ino == parsed[4]
      end
      private_class_method :tuple_matches?

      # An entry is racy when its recorded mtime is not strictly older than the run's recording instant — the
      # file was (or may have been) modified within the recording window, so its stat tuple cannot be trusted
      # to have settled. Such an entry always re-hashes. On a nanosecond-resolution filesystem this fires only
      # for a file edited during the analysis run itself.
      def self.racy?(parsed)
        parsed[2] >= parsed[5]
      end
      private_class_method :racy?

      # Full-nanosecond integer for a `Time` (from `File::Stat#mtime`/`#ctime`). Public so {GlobEntry} packs
      # its per-file rows with the identical resolution the FileEntry tuple uses.
      def self.ns_of(time)
        (time.tv_sec * 1_000_000_000) + time.tv_nsec
      end

      def self.ns(time)
        ns_of(time)
      end
      private_class_method :ns

      def self.now_ns
        Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond)
      end
      private_class_method :now_ns
    end
  end
end
