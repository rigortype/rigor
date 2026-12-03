# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "digest"
require "rigor/cache/file_digest"

RSpec.describe Rigor::Cache::FileDigest do
  let(:tmpdir) { Dir.mktmpdir("rigor-file-digest-spec-") }
  let(:path) { File.join(tmpdir, "a.rb") }

  before { File.write(path, "x = 1\n") }
  after { FileUtils.rm_rf(tmpdir) }

  def expected
    Digest::SHA256.file(path).hexdigest
  end

  describe ".hexdigest" do
    it "returns the file's SHA-256 hex digest" do
      expect(described_class.hexdigest(path)).to eq(expected)
    end

    it "digests directly (no memo) when no run scope is active" do
      allow(Digest::SHA256).to receive(:file).and_call_original
      described_class.hexdigest(path)
      described_class.hexdigest(path)
      # Without an active per-run table, every call recomputes.
      expect(Digest::SHA256).to have_received(:file).with(path).twice
    end

    it "digests a path at most once inside a run scope (memo dedup)" do
      exp = expected # capture before mocking so the assertion below adds no digest call
      described_class.with_run do
        allow(Digest::SHA256).to receive(:file).and_call_original
        first = described_class.hexdigest(path)
        second = described_class.hexdigest(path)
        expect(first).to eq(exp)
        expect(second).to eq(first)
        expect(Digest::SHA256).to have_received(:file).with(path).once
      end
    end

    it "returns identical digests across memoised and direct calls" do
      memoised = described_class.with_run { described_class.hexdigest(path) }
      expect(memoised).to eq(described_class.hexdigest(path))
    end
  end

  describe ".with_run" do
    it "installs a fresh table per scope (a file edited between runs re-digests)" do
      first = described_class.with_run { described_class.hexdigest(path) }
      File.write(path, "y = 2\n")
      second = described_class.with_run { described_class.hexdigest(path) }
      expect(second).not_to eq(first)
      expect(second).to eq(expected)
    end

    it "restores the previous table on exit, even on a raise" do
      described_class.with_run do
        outer = described_class.hexdigest(path)
        begin
          described_class.with_run { raise "boom" }
        rescue RuntimeError
          nil
        end
        # The inner scope's failure did not disturb the outer scope's memo.
        allow(Digest::SHA256).to receive(:file).and_call_original
        expect(described_class.hexdigest(path)).to eq(outer)
        expect(Digest::SHA256).not_to have_received(:file)
      end
    end

    it "does not leak the table after the block returns" do
      described_class.with_run { described_class.hexdigest(path) }
      allow(Digest::SHA256).to receive(:file).and_call_original
      described_class.hexdigest(path)
      described_class.hexdigest(path)
      # Back outside a run scope: no memo, both calls recompute.
      expect(Digest::SHA256).to have_received(:file).with(path).twice
    end

    # ADR-129: the run is one Frame, so the digest table, the stat table, the recording instant and the strict flag
    # leave together, and an inner run's four do not outlive it.
    it "restores the stat table, the recording instant and the strict flag of the outer run after a nested run" do
      described_class.with_run(strict: false) do
        outer_instant = described_class.recording_instant_ns
        described_class.validation_stat(path)
        begin
          described_class.with_run(strict: true) do
            expect(described_class.strict_validation?).to be(true)
            raise "boom"
          end
        rescue RuntimeError
          nil
        end

        expect(described_class.strict_validation?).to be(false)
        expect(described_class.recording_instant_ns).to eq(outer_instant)
        allow(File).to receive(:stat).and_call_original
        described_class.validation_stat(path)
        expect(File).not_to have_received(:stat)
      end
    end

    it "keeps the strict flag, the recording instant and the stat table to the run, not the thread" do
      instant = described_class.with_run(strict: true) do
        expect(described_class.strict_validation?).to be(true)
        described_class.recording_instant_ns
      end

      expect(described_class.strict_validation?).to be(false)
      expect(described_class.recording_instant_ns).to be > instant
      allow(File).to receive(:stat).and_call_original
      2.times { described_class.validation_stat(path) }
      expect(File).to have_received(:stat).with(path).twice
    end

    # An outer run that stat-ed a path (change detection) must not answer for a nested run: the file may have been
    # saved between them, and the inner run's validation would serve the pre-save tuple.
    it "gives a nested run a stat table of its own" do
      described_class.with_run do
        described_class.validation_stat(path)
        described_class.with_run do
          allow(File).to receive(:stat).and_call_original
          described_class.validation_stat(path)
          expect(File).to have_received(:stat).with(path).once
        end
      end
    end

    it "shares one stat per path inside a run" do
      described_class.with_run do
        allow(File).to receive(:stat).and_call_original
        2.times { described_class.validation_stat(path) }
        expect(File).to have_received(:stat).with(path).once
      end
    end

    it "propagates a read failure without memoising it" do
      missing = File.join(tmpdir, "gone.rb")
      described_class.with_run do
        expect { described_class.hexdigest(missing) }.to raise_error(SystemCallError)
        File.write(missing, "z = 3\n")
        # The earlier failure was not cached, so a now-readable path digests successfully.
        expect(described_class.hexdigest(missing)).to eq(Digest::SHA256.file(missing).hexdigest)
      end
    end
  end

  # A collecting run validates the effects entry and the diagnostics entry against the same
  # dependency descriptor; under the run's stable-filesystem premise the second stat pass is pure
  # repetition, so the validation side shares one stat per path per run scope.
  # ADR-45 WD2 (#1507) — a writer re-recording an entry refreshes its tuple after a `touch`, so the next
  # validation is a stat again; it must never turn a changed file's stale entry into a fresh one.
  describe ".refresh_stat" do
    def tuple(packed)
      packed.split[1, 4]
    end

    # Moves mtime/ctime (and the inode) without changing the bytes, as a checkout does.
    def rewrite_same_bytes
      bytes = File.binread(path)
      FileUtils.rm_f(path)
      File.binwrite(path, bytes)
      File.utime(Time.now - 10, Time.now - 10, path)
    end

    it "keeps an entry whose tuple still matches" do
      entry = described_class.with_run { described_class.pack_stat(path, expected) }
      expect(described_class.with_run { described_class.refresh_stat(path, entry) }).to eq(entry)
    end

    it "re-packs a touched file, whose bytes still match, against its current stat" do
      entry = described_class.with_run { described_class.pack_stat(path, expected) }
      rewrite_same_bytes
      refreshed = described_class.with_run { described_class.refresh_stat(path, entry) }

      expect(tuple(refreshed)).not_to eq(tuple(entry))
      expect(refreshed.split.first).to eq(expected)
      allow(described_class).to receive(:hexdigest).and_call_original
      expect(described_class.stat_fresh?(path, refreshed)).to be(true)
      expect(described_class).not_to have_received(:hexdigest)
    end

    it "leaves a changed file's entry as it was, so it stays stale" do
      entry = described_class.with_run { described_class.pack_stat(path, expected) }
      File.write(path, "x = 2\n")
      File.utime(Time.now - 10, Time.now - 10, path)
      refreshed = described_class.with_run { described_class.refresh_stat(path, entry) }

      expect(refreshed).to eq(entry)
      expect(described_class.stat_fresh?(path, refreshed)).to be(false)
    end

    # The per-run memo holds the digest change detection took, before the run; a file rewritten since, with its
    # size and mtime kept, must not have that old digest re-packed with its new stat.
    it "does not trust the run's memoised digest for a file rewritten since it was taken" do
      entry = described_class.with_run { described_class.pack_stat(path, expected) }
      kept = Time.now - 10
      File.utime(kept, kept, path)
      refreshed = described_class.with_run do
        described_class.hexdigest(path) # memoised: the bytes as change detection saw them
        File.write(path, "x = 9\n")
        File.utime(kept, kept, path)
        described_class.refresh_stat(path, entry)
      end

      expect(refreshed).to eq(entry)
      expect(described_class.stat_fresh?(path, refreshed)).to be(false)
    end

    # A save landing while the file is hashed, its mtime kept as `cp -p` keeps it: the digest is the old bytes,
    # and re-packing it with the new stat would vouch for bytes the hash never read.
    it "leaves the entry as it was when the file is rewritten while it is hashed" do
      digest = expected
      entry = described_class.with_run { described_class.pack_stat(path, digest) }
      kept = Time.now - 10
      File.utime(kept, kept, path)
      allow(Digest::SHA256).to receive(:file).and_wrap_original do |original, hashed|
        hashing = original.call(hashed)
        File.write(hashed, "x = 9\n")
        File.utime(kept, kept, hashed)
        hashing
      end
      refreshed = described_class.with_run { described_class.refresh_stat(path, entry) }

      expect(refreshed).to eq(entry)
      expect(described_class.with_run { described_class.stat_fresh?(path, refreshed) }).to be(false)
    end

    it "answers nil for an entry that is not a stat pack, and the entry itself for a vanished file" do
      entry = described_class.pack_stat(path, expected)
      expect(described_class.refresh_stat(path, "missing")).to be_nil
      FileUtils.rm_f(path)
      expect(described_class.refresh_stat(path, entry)).to eq(entry)
    end
  end

  describe "the validation stat memo" do
    def packed
      described_class.pack_stat(path, expected)
    end

    it "stats a path once across repeated validations inside one run scope" do
      entry = packed
      allow(File).to receive(:stat).and_call_original
      described_class.with_run do
        expect(described_class.stat_fresh?(path, entry)).to be(true)
        expect(described_class.stat_fresh?(path, entry)).to be(true)
      end
      expect(File).to have_received(:stat).with(path).once
    end

    it "stats directly when no run scope is active" do
      entry = packed
      allow(File).to receive(:stat).and_call_original
      described_class.stat_fresh?(path, entry)
      described_class.stat_fresh?(path, entry)
      expect(File).to have_received(:stat).with(path).twice
    end

    # The recording side packs the tuple a FUTURE run validates, after the content was read — it must
    # describe that moment, never an earlier probe's, or a mid-run edit could pair a pre-edit tuple
    # with post-edit content in the stored entry.
    it "keeps the recording side un-memoised even after a validation warmed the table" do
      entry = packed
      described_class.with_run do
        described_class.stat_fresh?(path, entry)
        allow(File).to receive(:stat).and_call_original
        described_class.pack_stat(path, expected)
        expect(File).to have_received(:stat).with(path).once
      end
    end
  end

  describe ".run?" do
    it "is true only while a run is installed" do
      inside = described_class.with_run { described_class.run? }

      expect([described_class.run?, inside]).to eq([false, true])
    end
  end

  # ADR-134 WD7 — a stat pack held in memory by a holder that outlives one run.
  describe ".stat_record and .revalidated_record" do
    def record_in_run = described_class.with_run { described_class.stat_record(path, described_class.hexdigest(path)) }

    def revalidated(record, **) = described_class.with_run(**) { described_class.revalidated_record(path, record) }

    def hashes
      count = 0
      allow(Digest::SHA256).to receive(:file).and_wrap_original do |original, *args|
        count += 1
        original.call(*args)
      end
      yield
      count
    end

    before { File.utime(Time.now - 60.5, Time.now - 60.5, path) }

    it "records the fields pack_stat packs" do
      record = nil
      packed = described_class.with_run do
        record = described_class.stat_record(path, "d")
        described_class.pack_stat(path, "d")
      end

      expect(record.join(" ")).to eq(packed)
      expect(record).to be_frozen
      expect(described_class.record_digest(record)).to eq("d")
      expect(described_class.stat_record(File.join(tmpdir, "missing.rb"), "d")).to be_nil
    end

    it "returns the same record, hashing nothing, while the tuple is settled and unmoved" do
      record = record_in_run
      kept = nil

      expect(hashes { kept = revalidated(record) }).to eq(0)
      expect(kept).to equal(record)
    end

    it "returns nil once the bytes no longer match, and when the file is gone" do
      record = record_in_run
      File.write(path, "x = 2\n")
      expect(revalidated(record)).to be_nil

      FileUtils.rm(path)
      expect(revalidated(record)).to be_nil
    end

    it "re-records a touched file against its current stat, so the next run hashes nothing" do
      record = record_in_run
      FileUtils.touch(path, mtime: Time.now - 30.25)
      fresh = nil

      expect(hashes { fresh = revalidated(record) }).to eq(1)
      expect(fresh).not_to equal(record)
      expect(described_class.record_digest(fresh)).to eq(described_class.record_digest(record))
      expect(revalidated(fresh)).to equal(fresh)
    end

    it "re-hashes a record whose mtime is not older than its recording instant" do
      record = record_in_run
      racy = [*record[0, 5], record[2]].freeze

      expect(hashes { revalidated(racy) }).to eq(1)
    end

    it "always hashes under strict validation, and keeps the record" do
      record = record_in_run
      kept = nil

      expect(hashes { kept = revalidated(record, strict: true) }).to eq(1)
      expect(kept).to equal(record)
    end

    it "tells a whole-second mtime from a fractional one" do
      fractional = record_in_run
      File.utime(Time.at(1_700_000_000), Time.at(1_700_000_000), path)

      expect(described_class.record_whole_second?(fractional)).to be(false)
      expect(described_class.record_whole_second?(record_in_run)).to be(true)
    end
  end
end
