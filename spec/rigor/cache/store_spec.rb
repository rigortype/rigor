# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"

RSpec.describe Rigor::Cache::Store do
  let(:tmpdir) { Dir.mktmpdir("rigor-cache-store-spec-") }
  let(:cache_root) { File.join(tmpdir, ".rigor", "cache") }
  let(:store) { described_class.new(root: cache_root) }
  let(:descriptor) { Rigor::Cache::Descriptor.new }

  after { FileUtils.rm_rf(tmpdir) }

  describe "#fetch_or_compute" do
    it "runs the block on cache miss and returns its value" do
      called = 0
      result = store.fetch_or_compute(
        producer_id: "test.producer", generation_cap: :unbounded, params: { x: 1 }, descriptor: descriptor
      ) do
        called += 1
        { value: 42 }
      end
      expect(called).to eq(1)
      expect(result).to eq(value: 42)
    end

    it "skips the block on cache hit and returns the stored value" do
      store.fetch_or_compute(
        producer_id: "test.producer", generation_cap: :unbounded, params: { x: 1 }, descriptor: descriptor
      ) do
        { value: 42 }
      end

      called = 0
      result = store.fetch_or_compute(
        producer_id: "test.producer", generation_cap: :unbounded, params: { x: 1 }, descriptor: descriptor
      ) do
        called += 1
        { value: 0 }
      end
      expect(called).to eq(0)
      expect(result).to eq(value: 42)
    end

    it "treats different params as different cache entries" do
      a = store.fetch_or_compute(
        producer_id: "p", generation_cap: :unbounded, params: { x: 1 }, descriptor: descriptor
      ) { :a }
      b = store.fetch_or_compute(
        producer_id: "p", generation_cap: :unbounded, params: { x: 2 }, descriptor: descriptor
      ) { :b }
      expect(a).to eq(:a)
      expect(b).to eq(:b)
    end

    it "treats different descriptors as different cache entries" do
      d1 = Rigor::Cache::Descriptor.new
      d2 = Rigor::Cache::Descriptor.new(
        files: [Rigor::Cache::Descriptor::FileEntry.new(path: "a.rb", comparator: :digest, value: "abc")]
      )
      a = store.fetch_or_compute(producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: d1) { :a }
      b = store.fetch_or_compute(producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: d2) { :b }
      expect(a).to eq(:a)
      expect(b).to eq(:b)
    end

    it "treats different producer_ids as different cache entries" do
      a = store.fetch_or_compute(
        producer_id: "p1", generation_cap: :unbounded, params: {}, descriptor: descriptor
      ) { :a }
      b = store.fetch_or_compute(
        producer_id: "p2", generation_cap: :unbounded, params: {}, descriptor: descriptor
      ) { :b }
      expect(a).to eq(:a)
      expect(b).to eq(:b)
    end

    it "round-trips Marshal-serialisable values" do
      payload = { strings: %w[a b], symbols: %i[x y], nested: { n: 1 } }
      store.fetch_or_compute(
        producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor
      ) { payload }
      result = store.fetch_or_compute(
        producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor
      ) { :should_not_run }
      expect(result).to eq(payload)
    end

    it "rejects an invalid producer_id (only [a-z0-9._-] allowed)" do
      expect do
        store.fetch_or_compute(
          producer_id: "Bad/Producer", generation_cap: :unbounded, params: {}, descriptor: descriptor
        ) { :v }
      end.to raise_error(ArgumentError, /producer_id/)
    end
  end

  describe "on-disk layout" do
    it "writes a sharded path .rigor/cache/<producer-id>/<2-prefix>/<62-suffix>.entry" do
      key = descriptor.cache_key_for(producer_id: "p", params: { x: 1 })
      store.fetch_or_compute(
        producer_id: "p", generation_cap: :unbounded, params: { x: 1 }, descriptor: descriptor
      ) { :v }

      expected = File.join(cache_root, "p", key[0, 2], "#{key[2..]}.entry")
      expect(File.exist?(expected)).to be true
    end

    it "writes a schema_version.txt marker at the cache root" do
      store.fetch_or_compute(producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor) { :v }
      marker = File.join(cache_root, "schema_version.txt")
      expect(File.read(marker).strip).to eq(described_class.schema_marker_value)
    end

    it "deflates the value payload at DEFLATE_LEVEL (#1507: the level is on the edit path)" do
      key = descriptor.cache_key_for(producer_id: "p", params: {})
      store.fetch_or_compute(producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor) { :v }
      bytes = File.binread(File.join(cache_root, "p", key[0, 2], "#{key[2..]}.entry"))
      descriptor_size, offset = store.send(:read_varint, bytes, described_class::HEADER.bytesize)
      _value_size, offset = store.send(:read_varint, bytes, offset + descriptor_size)
      # A zlib stream's second byte carries the level: 0x01 is BEST_SPEED, 0x9c the default.
      expect(bytes.byteslice(offset, 2)).to eq("\x78\x01".b)
    end

    it "leaves no .tmp files behind on a successful write" do
      store.fetch_or_compute(producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor) { :v }
      stragglers = Dir.glob(File.join(cache_root, "**", "*.tmp.*"))
      expect(stragglers).to be_empty
    end
  end

  describe "schema_marker_value (payload ABI version)" do
    it "folds Rigor::VERSION into the marker alongside the descriptor and format versions" do
      expect(described_class.schema_marker_value)
        .to eq("#{Rigor::VERSION}.#{Rigor::Cache::Descriptor::SCHEMA_VERSION}.#{described_class::FORMAT_VERSION}")
    end
  end

  describe "schema-version mismatch" do
    it "drops the cache directory when the marker disagrees with SCHEMA_VERSION" do
      store.fetch_or_compute(
        producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor
      ) { :first }
      File.write(File.join(cache_root, "schema_version.txt"), "999")

      # The disk-level schema-mismatch recovery applies on the disk-read path. A fresh `Store` (process restart / new
      # CLI invocation) is the scenario that triggers it; the same-instance in-memory memo would skip the disk read
      # entirely.
      fresh_store = described_class.new(root: cache_root)
      called = 0
      result = fresh_store.fetch_or_compute(
        producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor
      ) do
        called += 1
        :second
      end
      expect(called).to eq(1)
      expect(result).to eq(:second)
      expect(File.read(File.join(cache_root, "schema_version.txt")).strip)
        .to eq(described_class.schema_marker_value)
    end
  end

  describe "format-version marker (ADR-54)" do
    it "clears the root left by a pre-compression Rigor (old marker without the format suffix)" do
      # A pre-WD2 cache: marker carries only the descriptor schema ("3"), and its entries are unreadable v1 bytes that
      # no run would otherwise ever reclaim (they sit below the eviction cap).
      FileUtils.mkdir_p(File.join(cache_root, "p", "ab"))
      stale_entry = File.join(cache_root, "p", "ab", "cdef.entry")
      File.binwrite(stale_entry, "RIGOR\x00\x01stale-v1-bytes#{"\x00" * 32}")
      File.write(File.join(cache_root, "schema_version.txt"),
                 "#{Rigor::Cache::Descriptor::SCHEMA_VERSION}\n")

      described_class.new(root: cache_root)
                     .fetch_or_compute(
                       producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor
                     ) { :fresh }

      expect(File.exist?(stale_entry)).to be(false)
      expect(File.read(File.join(cache_root, "schema_version.txt")).strip)
        .to eq(described_class.schema_marker_value)
    end

    # Issue #4118 — format 4 dumped an `RBS::AST::Comment` as its ivars, and under rbs 4.3 that form reads back
    # with empty text. Such a blob still unmarshals, so only the format bump to 5 keeps it from being served.
    context "with an entry written under format 4 holding an ivar-form RBS comment" do
      def ivar_form_dump(object)
        klass = object.class
        hook = klass.instance_method(:marshal_dump)
        klass.send(:remove_method, :marshal_dump)
        Marshal.dump(object)
      ensure
        klass.send(:define_method, :marshal_dump, hook)
      end

      def fetch_comment(from)
        called = 0
        value = from.fetch_or_compute(
          producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor
        ) do
          called += 1
          :recomputed
        end
        [value, called]
      end

      # Rewrites what the current format wrote into what format 4 wrote: the root marker's format suffix and each
      # entry's header byte (re-sealing the SHA-256 trailer). The payload is untouched.
      def downgrade_to_format_four!
        File.write(File.join(cache_root, "schema_version.txt"),
                   "#{described_class::PAYLOAD_ABI_VERSION}.#{Rigor::Cache::Descriptor::SCHEMA_VERSION}.4\n")
        entries = Dir.glob(File.join(cache_root, "p", "**", "*.entry"))
        raise "expected the one entry the fixture wrote, found #{entries.size}" unless entries.size == 1

        entries.each do |path|
          bytes = File.binread(path)
          header = described_class::HEADER.bytesize
          body = "RIGOR\x00\x04".b + bytes.byteslice(header, bytes.bytesize - header - 32)
          File.binwrite(path, body + Digest::SHA256.digest(body))
        end
      end

      before do
        require "rigor/cache/rbs_environment_marshal_patch"
        buffer = RBS::Buffer.new(name: "fixture.rbs", content: "# Greets the caller.\nclass C\nend\n")
        blob = ivar_form_dump(RBS::Parser.parse_signature(buffer)[2].last.comment)
        described_class.new(root: cache_root).fetch_or_compute(
          producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor, serialize: ->(_) { blob }
        ) { :written }
        downgrade_to_format_four!
      end

      it "reads the entry as a miss through a writable store" do
        expect(fetch_comment(described_class.new(root: cache_root))).to eq([:recomputed, 1])
      end

      it "reads the entry as a miss through a read-only store" do
        expect(fetch_comment(described_class.new(root: cache_root, read_only: true))).to eq([:recomputed, 1])
      end
    end
  end

  describe "custom serialize: / deserialize: (v0.0.9 C1)" do
    let(:upcase_serialize) { :upcase.to_proc }
    let(:downcase_deserialize) { :downcase.to_proc }

    it "round-trips through the supplied callables" do
      store.fetch_or_compute(
        producer_id: "demo", generation_cap: :unbounded, params: {}, descriptor: descriptor,
        serialize: upcase_serialize, deserialize: downcase_deserialize
      ) { "hello" }

      result = store.fetch_or_compute(
        producer_id: "demo", generation_cap: :unbounded, params: {}, descriptor: descriptor,
        serialize: upcase_serialize, deserialize: downcase_deserialize
      ) { :should_not_run }

      # The value was UPCASE-ed on write, then downcase-d on read.
      expect(result).to eq("hello")
    end

    it "stores raw serialised bytes (no Marshal wrapping) under the deflate envelope" do
      json_serialize = ->(value) { JSON.generate(value) }
      seen_bytes = nil
      json_deserialize = lambda { |bytes|
        seen_bytes = bytes.dup
        JSON.parse(bytes)
      }
      store.fetch_or_compute(
        producer_id: "demo", generation_cap: :unbounded, params: {}, descriptor: descriptor,
        serialize: json_serialize, deserialize: json_deserialize
      ) { { "name" => "Alice", "age" => 30 } }

      key = descriptor.cache_key_for(producer_id: "demo", params: {})
      entry_path = File.join(cache_root, "demo", key[0, 2], "#{key[2..]}.entry")
      bytes = File.binread(entry_path)
      # ADR-54 WD2 — the value payload is zlib-deflated on disk, so the serialiser output no longer appears verbatim in
      # the file...
      expect(bytes).not_to include('{"name":"Alice","age":30}')

      # ...but the deserialiser receives EXACTLY the serialiser's bytes back (no Marshal wrapping; compression is
      # transparent at the contract layer). A fresh Store forces the disk read.
      fresh = described_class.new(root: cache_root)
      result = fresh.fetch_or_compute(
        producer_id: "demo", generation_cap: :unbounded, params: {}, descriptor: descriptor,
        serialize: json_serialize, deserialize: json_deserialize
      ) { :should_not_run }
      expect(seen_bytes).to eq('{"name":"Alice","age":30}')
      expect(result).to eq({ "name" => "Alice", "age" => 30 })
    end

    it "treats a pre-compression (format v1) entry as a cache miss" do
      store.fetch_or_compute(
        producer_id: "demo", generation_cap: :unbounded, params: {}, descriptor: descriptor
      ) { :v2_value }
      key = descriptor.cache_key_for(producer_id: "demo", params: {})
      entry_path = File.join(cache_root, "demo", key[0, 2], "#{key[2..]}.entry")
      bytes = File.binread(entry_path).dup
      bytes[6] = "\x01".b # rewind the format-version byte to v1

      File.binwrite(entry_path, bytes)

      called = 0
      result = described_class.new(root: cache_root).fetch_or_compute(
        producer_id: "demo", generation_cap: :unbounded, params: {}, descriptor: descriptor
      ) do
        called += 1
        :recomputed
      end
      expect(called).to eq(1)
      expect(result).to eq(:recomputed)
    end

    it "raises TypeError when serialize returns a non-String" do
      bad = ->(_) { 42 }
      expect do
        store.fetch_or_compute(
          producer_id: "demo", generation_cap: :unbounded, params: {}, descriptor: descriptor, serialize: bad
        ) { "x" }
      end.to raise_error(TypeError, /serialize must return a String/)
    end

    it "treats a deserialize raise as a cache miss" do
      identity = ->(v) { v }
      raising = ->(_) { raise "boom" }
      store.fetch_or_compute(
        producer_id: "demo", generation_cap: :unbounded, params: {}, descriptor: descriptor,
        serialize: identity, deserialize: identity
      ) { "first" }
      # `Store#fetch_or_compute` memoises the produced value in-process; the disk-read deserialise path is exercised by
      # a fresh `Store` ("process restart" scenario).
      fresh_store = described_class.new(root: cache_root)
      result = fresh_store.fetch_or_compute(
        producer_id: "demo", generation_cap: :unbounded, params: {}, descriptor: descriptor,
        serialize: identity, deserialize: raising
      ) { "second" }
      expect(result).to eq("second")
    end

    it "keeps the default Marshal path unchanged when serialize/deserialize are omitted" do
      result = store.fetch_or_compute(
        producer_id: "demo", generation_cap: :unbounded, params: {}, descriptor: descriptor
      ) do
        { complex: [1, "two", :three] }
      end
      expect(result).to eq(complex: [1, "two", :three])

      hit = store.fetch_or_compute(
        producer_id: "demo", generation_cap: :unbounded, params: {}, descriptor: descriptor
      ) { :should_not_run }
      expect(hit).to eq(complex: [1, "two", :three])
    end
  end

  describe "#fetch_or_validate (ADR-45 record-and-validate)" do
    def fresh_descriptor(path, value)
      Rigor::Cache::Descriptor.new(
        files: [Rigor::Cache::Descriptor::FileEntry.new(path: path, comparator: :digest,
                                                        value: Digest::SHA256.hexdigest(value))]
      )
    end

    it "misses, runs the block, writes, and returns the produced value" do
      called = 0
      result = store.fetch_or_validate(
        producer_id: "p", generation_cap: :unbounded, key_descriptor: descriptor, params: { x: 1 }
      ) do
        called += 1
        [{ v: 42 }, Rigor::Cache::Descriptor.new]
      end

      expect(called).to eq(1)
      expect(result).to eq(v: 42)
      key = descriptor.cache_key_for(producer_id: "p", params: { x: 1 })
      expect(File.exist?(File.join(cache_root, "p", key[0, 2], "#{key[2..]}.entry"))).to be(true)
    end

    it "serves a fresh entry as a hit without re-running the block, across a fresh Store" do
      file = File.join(tmpdir, "dep.txt")
      File.write(file, "v1")
      produce = lambda do
        content = File.read(file)
        [content, fresh_descriptor(file, content)]
      end

      first = described_class.new(root: cache_root).fetch_or_validate(
        producer_id: "p", generation_cap: :unbounded, key_descriptor: Rigor::Cache::Descriptor.new, params: {}, &produce
      )
      expect(first).to eq("v1")

      called = 0
      second_store = described_class.new(root: cache_root)
      second = second_store.fetch_or_validate(
        producer_id: "p", generation_cap: :unbounded, key_descriptor: Rigor::Cache::Descriptor.new, params: {}
      ) do
        called += 1
        ["should-not-run", Rigor::Cache::Descriptor.new]
      end
      expect(called).to eq(0)
      expect(second).to eq("v1")
      expect(second_store.stats).to include(hits: 1, misses: 0)
    end

    it "recomputes when the stored dependency_descriptor is stale (dependency file changed)" do
      file = File.join(tmpdir, "dep.txt")
      File.write(file, "v1")

      run = lambda do |s|
        s.fetch_or_validate(
          producer_id: "p", generation_cap: :unbounded, key_descriptor: Rigor::Cache::Descriptor.new, params: {}
        ) do
          content = File.read(file)
          [content, fresh_descriptor(file, content)]
        end
      end

      expect(run.call(described_class.new(root: cache_root))).to eq("v1")

      File.write(file, "v2")
      called = 0
      result = described_class.new(root: cache_root).fetch_or_validate(
        producer_id: "p", generation_cap: :unbounded, key_descriptor: Rigor::Cache::Descriptor.new, params: {}
      ) do
        called += 1
        content = File.read(file)
        [content, fresh_descriptor(file, content)]
      end
      expect(called).to eq(1)
      expect(result).to eq("v2")
    end

    # #1558 — a hit runs no block, so `on_hit:` is how the caller learns what the served value was computed
    # from: `Plugin::Base#cache_for` replays it into the plugin's IoBoundary. A miss recorded its own reads.
    it "hands a fresh hit's stored dependency descriptor to on_hit:, and never calls it on a miss" do
      file = File.join(tmpdir, "dep.txt")
      File.write(file, "v1")
      seen = []
      fetch = lambda do
        described_class.new(root: cache_root).fetch_or_validate(
          producer_id: "p", generation_cap: :unbounded, key_descriptor: Rigor::Cache::Descriptor.new, params: {},
          on_hit: ->(dependencies) { seen << dependencies }
        ) do
          content = File.read(file)
          [content, fresh_descriptor(file, content)]
        end
      end

      expect(fetch.call).to eq("v1")
      expect(seen).to be_empty

      expect(fetch.call).to eq("v1")
      expect(seen).to eq([fresh_descriptor(file, "v1")])

      File.write(file, "v2")
      expect(fetch.call).to eq("v2")
      expect(seen.size).to eq(1)
    end

    # ADR-45 WD1 (#577) — the negative half of the dependency set: a value computed on a file's ABSENCE
    # records an absence row, stays a hit while the file is still missing, and recomputes once it appears.
    it "serves a hit while a recorded-absent dependency stays missing, and recomputes once it appears" do
      missing = File.join(tmpdir, "db", "schema.rb")
      absent_descriptor = Rigor::Cache::Descriptor.new(
        files: [Rigor::Cache::Descriptor::FileEntry.absent(path: missing)]
      )
      run = lambda do |s|
        s.fetch_or_validate(
          producer_id: "p", generation_cap: :unbounded, key_descriptor: Rigor::Cache::Descriptor.new, params: {}
        ) do
          if File.exist?(missing)
            content = File.read(missing)
            ["full", fresh_descriptor(missing, content)]
          else
            ["reduced", absent_descriptor]
          end
        end
      end

      expect(run.call(described_class.new(root: cache_root))).to eq("reduced")

      # No-churn control: nothing changed, so the next process is served the entry — an absence row must
      # not thrash.
      unchanged = described_class.new(root: cache_root)
      expect(run.call(unchanged)).to eq("reduced")
      expect(unchanged.stats).to include(hits: 1, misses: 0)

      FileUtils.mkdir_p(File.dirname(missing))
      File.write(missing, "create_table")
      appeared = described_class.new(root: cache_root)
      expect(run.call(appeared)).to eq("full")
      expect(appeared.stats).to include(hits: 0, misses: 1)
    end

    it "increments misses (and writes on success) on every miss, hits on a fresh re-read" do
      3.times do |i|
        described_class.new(root: cache_root).fetch_or_validate(
          producer_id: "demo", generation_cap: :unbounded, key_descriptor: descriptor, params: { i: i }
        ) { [i, Rigor::Cache::Descriptor.new] }
      end
      hit_store = described_class.new(root: cache_root)
      2.times do
        hit_store.fetch_or_validate(
          producer_id: "demo", generation_cap: :unbounded, key_descriptor: descriptor, params: { i: 0 }
        ) { [:unused, Rigor::Cache::Descriptor.new] }
      end

      stats = hit_store.stats
      expect(stats).to include(misses: 0, writes: 0, hits: 2)
    end

    it "treats a missing block as [nil, Descriptor.new] and does not raise" do
      result = store.fetch_or_validate(
        producer_id: "p", generation_cap: :unbounded, key_descriptor: descriptor, params: {}
      )
      expect(result).to be_nil
    end

    it "does not write to disk and does not raise when read_only" do
      ro = described_class.new(root: cache_root, read_only: true)
      called = 0
      result = ro.fetch_or_validate(
        producer_id: "p", generation_cap: :unbounded, key_descriptor: descriptor, params: {}
      ) do
        called += 1
        [:v, Rigor::Cache::Descriptor.new]
      end

      expect(called).to eq(1)
      expect(result).to eq(:v)
      key = descriptor.cache_key_for(producer_id: "p", params: {})
      expect(File.exist?(File.join(cache_root, "p", key[0, 2], "#{key[2..]}.entry"))).to be(false)
      expect(ro.stats).to include(writes: 0, misses: 1)
    end

    it "raises TypeError when serialize returns a non-String (write-contract errors stay visible)" do
      bad = ->(_) { 42 }
      expect do
        store.fetch_or_validate(
          producer_id: "p", generation_cap: :unbounded, key_descriptor: descriptor, params: {}, serialize: bad
        ) do
          ["v", Rigor::Cache::Descriptor.new]
        end
      end.to raise_error(TypeError, /serialize must return a String/)
    end
  end

  # ADR-45 WD2 (#1507) — the pieces the `--incremental` session's run-result slot is written and carried with.
  describe "#store_validated / #peek_unvalidated / #discard" do
    let(:dependency) { File.join(tmpdir, "dep.txt") }

    def dependencies(content)
      Rigor::Cache::Descriptor.new(
        files: [Rigor::Cache::Descriptor::FileEntry.new(path: dependency, comparator: :digest,
                                                        value: Digest::SHA256.hexdigest(content))]
      )
    end

    def write(value, content)
      store.store_validated(producer_id: "p", key_descriptor: descriptor, generation_cap: 1, value: value,
                            dependencies: dependencies(content))
    end

    it "writes in the record-and-validate format, so the entry validates like any other" do
      File.write(dependency, "v1")
      expect(write("answer", "v1")).to be(true)

      fresh = described_class.new(root: cache_root)
      expect(fresh.peek_validated(producer_id: "p", key_descriptor: descriptor)).to eq("answer")
      File.write(dependency, "v2")
      expect(fresh.peek_validated(producer_id: "p", key_descriptor: descriptor)).to be_nil
    end

    it "overwrites an entry that still validates, which fetch_or_validate would have served instead" do
      File.write(dependency, "v1")
      write("first", "v1")
      write("second", "v1")
      expect(described_class.new(root: cache_root).peek_validated(producer_id: "p", key_descriptor: descriptor))
        .to eq("second")
    end

    it "reads a stale entry's value without validating it, and nil where there is no entry" do
      File.write(dependency, "v1")
      write("answer", "v1")
      File.write(dependency, "v2")

      fresh = described_class.new(root: cache_root)
      expect(fresh.peek_validated(producer_id: "p", key_descriptor: descriptor)).to be_nil
      expect(fresh.peek_unvalidated(producer_id: "p", key_descriptor: descriptor)).to eq("answer")
      expect(fresh.peek_unvalidated(producer_id: "other", key_descriptor: descriptor)).to be_nil
      expect(fresh.stats).to include(hits: 0, misses: 0)
    end

    it "removes one entry, and leaves a read-only store's alone" do
      File.write(dependency, "v1")
      write("answer", "v1")
      described_class.new(root: cache_root, read_only: true).discard(producer_id: "p", key_descriptor: descriptor)
      expect(store.peek_unvalidated(producer_id: "p", key_descriptor: descriptor)).to eq("answer")

      store.discard(producer_id: "p", key_descriptor: descriptor)
      expect(store.peek_unvalidated(producer_id: "p", key_descriptor: descriptor)).to be_nil
      expect(Dir.glob(File.join(cache_root, "p", "**", "*.entry"))).to be_empty
    end
  end

  describe "#stats (v0.0.9 group A slice 3)" do
    it "starts at zero hits / misses / writes" do
      expect(store.stats).to include(hits: 0, misses: 0, writes: 0)
      expect(store.stats.fetch(:by_producer)).to be_empty
    end

    it "increments misses and writes on a cache miss, hits on subsequent reads" do
      3.times do |i|
        store.fetch_or_compute(
          producer_id: "demo", generation_cap: :unbounded, params: { i: i }, descriptor: descriptor
        ) { i }
      end
      store.fetch_or_compute(
        producer_id: "demo", generation_cap: :unbounded, params: { i: 0 }, descriptor: descriptor
      ) { :unused }
      store.fetch_or_compute(
        producer_id: "demo", generation_cap: :unbounded, params: { i: 0 }, descriptor: descriptor
      ) { :unused }

      stats = store.stats
      expect(stats).to include(misses: 3, writes: 3, hits: 2)
      expect(stats.fetch(:by_producer)).to include("demo" => { hits: 2, misses: 3, writes: 3 })
    end

    it "tracks counters separately per producer" do
      store.fetch_or_compute(
        producer_id: "alpha", generation_cap: :unbounded, params: {}, descriptor: descriptor
      ) { :a }
      store.fetch_or_compute(producer_id: "beta", generation_cap: :unbounded, params: {}, descriptor: descriptor) { :b }
      store.fetch_or_compute(
        producer_id: "alpha", generation_cap: :unbounded, params: {}, descriptor: descriptor
      ) { :unused }

      by_producer = store.stats.fetch(:by_producer)
      expect(by_producer.fetch("alpha")).to eq(hits: 1, misses: 1, writes: 1)
      expect(by_producer.fetch("beta")).to eq(hits: 0, misses: 1, writes: 1)
    end

    it "returns a frozen snapshot so callers cannot mutate the live counters" do
      store.fetch_or_compute(producer_id: "demo", generation_cap: :unbounded, params: {}, descriptor: descriptor) { :v }
      snapshot = store.stats
      expect(snapshot).to be_frozen
      expect(snapshot.fetch(:by_producer)).to be_frozen
      expect(snapshot.fetch(:by_producer).fetch("demo")).to be_frozen
    end
  end

  describe ".disk_inventory" do
    it "returns nil schema_version and an empty producer list when the root does not exist" do
      inv = described_class.disk_inventory(root: cache_root)
      expect(inv[:schema_version]).to be_nil
      expect(inv[:producers]).to eq([])
      expect(inv[:total_entries]).to eq(0)
    end

    it "reports per-producer entry counts after writes" do
      store.fetch_or_compute(
        producer_id: "alpha", generation_cap: :unbounded, params: { x: 1 }, descriptor: descriptor
      ) { :a }
      store.fetch_or_compute(
        producer_id: "alpha", generation_cap: :unbounded, params: { x: 2 }, descriptor: descriptor
      ) { :b }
      store.fetch_or_compute(producer_id: "beta", generation_cap: :unbounded, params: {}, descriptor: descriptor) { :c }

      inv = described_class.disk_inventory(root: cache_root)
      expect(inv[:schema_version]).to eq(described_class.schema_marker_value)
      expect(inv[:total_entries]).to eq(3)
      expect(inv[:total_bytes]).to be > 0
      ids = inv[:producers].map { |p| p[:id] }
      expect(ids).to contain_exactly("alpha", "beta")
      alpha = inv[:producers].find { |p| p[:id] == "alpha" }
      expect(alpha[:entries]).to eq(2)
      expect(alpha[:bytes]).to be > 0
    end
  end

  describe "corruption tolerance" do
    let(:key) { descriptor.cache_key_for(producer_id: "p", params: {}) }
    let(:entry_path) { File.join(cache_root, "p", key[0, 2], "#{key[2..]}.entry") }

    before do
      store.fetch_or_compute(
        producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor
      ) { :first }
    end

    # The corruption-tolerance cases simulate the disk being mutated externally (e.g. by a buggy editor or a crash
    # mid-write). The fault-tolerance guarantee is "a fresh process reading the corrupt entry treats it as a miss"; an
    # in-process `Store` that already produced the value legitimately keeps it in memory and never touches disk. Each
    # test re-creates the `Store` post-corruption to exercise the fault-tolerance path.
    def fresh_store_after_corruption
      described_class.new(root: cache_root)
    end

    it "treats a truncated entry file as a cache miss" do
      bytes = File.binread(entry_path)
      File.binwrite(entry_path, bytes[0, bytes.bytesize - 5])

      called = 0
      result = fresh_store_after_corruption.fetch_or_compute(
        producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor
      ) do
        called += 1
        :second
      end
      expect(called).to eq(1)
      expect(result).to eq(:second)
    end

    it "treats a bad magic header as a cache miss and overwrites" do
      File.binwrite(entry_path, "GARBAGE\x00\x01#{"\x00" * 64}")

      called = 0
      result = fresh_store_after_corruption.fetch_or_compute(
        producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor
      ) do
        called += 1
        :second
      end
      expect(called).to eq(1)
      expect(result).to eq(:second)
    end

    it "treats a bad SHA-256 trailer as a cache miss" do
      bytes = File.binread(entry_path).dup
      bytes[-1] = bytes[-1] == "\x00".b ? "\x01".b : "\x00".b
      File.binwrite(entry_path, bytes)

      called = 0
      result = fresh_store_after_corruption.fetch_or_compute(
        producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor
      ) do
        called += 1
        :second
      end
      expect(called).to eq(1)
      expect(result).to eq(:second)
    end
  end

  describe "atomic write (#write_entry / #atomically_replace)" do
    it "round-trips the exact written value and leaves no .tmp file behind" do
      store.fetch_or_compute(
        producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor
      ) { "the-value" }
      key = descriptor.cache_key_for(producer_id: "p", params: {})
      entry_path = File.join(cache_root, "p", key[0, 2], "#{key[2..]}.entry")

      expect(File.exist?(entry_path)).to be(true)
      expect(Dir.glob("#{entry_path}.tmp.*")).to be_empty

      fresh = described_class.new(root: cache_root)
      result = fresh.fetch_or_compute(
        producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor
      ) { :should_not_run }
      expect(result).to eq("the-value")
    end

    it "derives the temp filename's random suffix from SecureRandom.hex(4) (16 hex chars)" do
      allow(SecureRandom).to receive(:hex).and_call_original
      store.fetch_or_compute(producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor) { :v }
      # `at_least`: the marker is published through the same temp-file-then-rename helper, so a single fetch
      # over a fresh root draws two suffixes. The claim is where the suffix comes from, not how many.
      expect(SecureRandom).to have_received(:hex).with(4).at_least(:once)
    end

    it "leaves no .tmp file behind when the rename itself fails" do
      # Repair the marker first: it is published by rename too, so an unqualified stub would fail the
      # constructor's repair and this example would never reach the ENTRY write it is about.
      store.fetch_or_compute(
        producer_id: "p", generation_cap: :unbounded, params: { warm: true }, descriptor: descriptor
      ) { "warm" }
      allow(File).to receive(:rename).and_raise(Errno::ENOSPC)

      expect do
        store.fetch_or_compute(producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor) { "v" }
      end.not_to raise_error

      expect(Dir.glob(File.join(cache_root, "**", "*.tmp.*"))).to be_empty
    end

    it "does not collide across concurrent writers targeting the same entry (unique temp names)" do
      key = descriptor.cache_key_for(producer_id: "p", params: {})
      entry_path = File.join(cache_root, "p", key[0, 2], "#{key[2..]}.entry")

      threads = Array.new(16) do |i|
        Thread.new do
          described_class.new(root: cache_root).fetch_or_compute(
            producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor
          ) { "value-#{i}" }
        end
      end
      threads.each(&:join)

      # Every writer raced for the SAME entry; the last rename wins but the entry must be intact (one of the written
      # values) and no temp file from any writer is left behind — collisions there would clobber a sibling writer's
      # in-flight temp file.
      expect(Dir.glob("#{entry_path}.tmp.*")).to be_empty
      final = described_class.new(root: cache_root).fetch_or_compute(
        producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor
      ) { :should_not_run }
      expect(final).to match(/\Avalue-\d+\z/)
    end
  end

  # Issue #807. Constructing a Store repairs `schema_version.txt`, and its reader is another PROCESS's
  # constructor, which holds no lock. An in-place write let that reader see the file empty, decide the marker
  # disagreed, and clear the whole cache root — under, among others, a sibling between its own existence
  # check and its read, which surfaced as `Errno::ENOENT` out of `#read_entry`. Two `rigor check` runs over
  # one fresh `.rigor/cache` are enough.
  describe "concurrent marker repair (issue #807)" do
    # Built once on the main thread and only then handed to the racing threads: `let` memoization is not
    # thread-safe, so no example may reach `descriptor` from inside one.
    def reader_over(desc)
      lambda do |store, n, produce|
        store.fetch_or_compute(
          producer_id: "p", generation_cap: :unbounded, params: { n: n }, descriptor: desc
        ) { "#{produce}-#{n}" }
      end
    end

    # Releases `count` threads at once, each constructing its own Store over `root` and then reading every
    # entry, and collects whatever escaped them.
    def race_constructors(root, read, entries, count)
      errors = []
      mutex = Mutex.new
      gate = Queue.new
      threads = Array.new(count) do
        Thread.new do
          gate.pop
          store = described_class.new(root: root)
          entries.times { |n| read.call(store, n, "recomputed") }
        rescue StandardError => e
          mutex.synchronize { errors << e }
        end
      end
      sleep 0.05 # let every thread reach the gate, so the repairs really do coincide
      count.times { gate << :go }
      threads.each(&:join)
      errors
    end

    it "publishes the marker by rename, so a concurrent reader never sees it empty" do
      renamed = []
      allow(File).to receive(:rename).and_wrap_original do |original, from, to|
        renamed << to
        original.call(from, to)
      end

      described_class.new(root: cache_root)
                     .fetch_or_compute(
                       producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor
                     ) { :v }

      marker = File.join(cache_root, "schema_version.txt")
      expect(renamed).to include(marker)
      expect(File.read(marker).strip).to eq(described_class.schema_marker_value)
      expect(Dir.glob("#{marker}.tmp.*")).to be_empty
    end

    it "treats an EMPTY marker as a missing one rather than clearing the root" do
      store.fetch_or_compute(
        producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor
      ) { :first }
      key = descriptor.cache_key_for(producer_id: "p", params: {})
      entry_path = File.join(cache_root, "p", key[0, 2], "#{key[2..]}.entry")
      File.write(File.join(cache_root, "schema_version.txt"), "")

      result = described_class.new(root: cache_root).fetch_or_compute(
        producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor
      ) { :second }

      expect(File.exist?(entry_path)).to be(true)
      expect(result).to eq(:first)
      expect(File.read(File.join(cache_root, "schema_version.txt")).strip)
        .to eq(described_class.schema_marker_value)
    end

    it "reads an entry unlinked between the existence check and the open as a miss" do
      store.fetch_or_compute(
        producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor
      ) { :first }
      fresh = described_class.new(root: cache_root)
      # What a sibling's `clear_cache_root!` (or an eviction sweep) does to a file this reader has already
      # stat'd. It must read as the same miss a never-written entry does, not escape as `Errno::ENOENT`.
      allow(File).to receive(:binread).and_raise(Errno::ENOENT)

      called = 0
      result = fresh.fetch_or_compute(
        producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor
      ) do
        called += 1
        :second
      end

      expect(called).to eq(1)
      expect(result).to eq(:second)
    end

    it "survives many stores constructed over one root left stale by an earlier release" do
      entries = 250
      root = File.join(tmpdir, "upgrade-race")
      read = reader_over(descriptor)
      seed = described_class.new(root: root)
      entries.times { |n| read.call(seed, n, "seed") }
      # Every process starting now finds a stale marker and takes the clear-the-root path, so each one's
      # clear races the others' reads. Pre-fix this raised `Errno::ENOENT` out of `#read_entry` on 12 of 13
      # measured runs; the three examples above pin the same fix deterministically.
      File.write(File.join(root, "schema_version.txt"), "0.0.0.0.0\n")

      errors = race_constructors(root, read, entries, 48)

      expect(errors).to be_empty, "raised: #{errors.map(&:inspect).uniq.first(3).join(', ')}"
      expect(File.read(File.join(root, "schema_version.txt")).strip)
        .to eq(described_class.schema_marker_value)
    end
  end

  describe "#write_varint (private LEB128 encoder)" do
    it "raises ArgumentError for a negative value" do
      expect do
        store.send(:write_varint, +"".b, -1)
      end.to raise_error(ArgumentError, "varint must be non-negative")
    end
  end

  describe "#evict! (ADR-6 LRU eviction)" do
    def write_entry(store, producer_id, key, value)
      store.fetch_or_compute(
        producer_id: producer_id, generation_cap: :unbounded, params: { k: key },
        descriptor: Rigor::Cache::Descriptor.new
      ) { value }
    end

    it "is a no-op when max_bytes is not configured" do
      store_no_cap = described_class.new(root: cache_root)
      write_entry(store_no_cap, "evict.test", "a", "x" * 1000)
      expect { store_no_cap.evict! }.not_to raise_error
      expect(Dir.glob(File.join(cache_root, "**", "*.entry")).size).to eq(1)
    end

    it "removes the oldest entry when total size exceeds the cap" do
      capped = described_class.new(root: cache_root, max_bytes: 1)
      write_entry(capped, "evict.test", "a", "content_a")
      write_entry(capped, "evict.test", "b", "content_b")

      entries_before = Dir.glob(File.join(cache_root, "**", "*.entry"))
      expect(entries_before.size).to eq(2)

      capped.evict!

      entries_after = Dir.glob(File.join(cache_root, "**", "*.entry"))
      expect(entries_after.size).to be < 2
    end

    it "keeps entries whose total is under the cap" do
      # Cap large enough to hold both entries.
      large_cap = described_class.new(root: cache_root, max_bytes: 10 * 1024 * 1024)
      write_entry(large_cap, "evict.test", "a", "content_a")
      write_entry(large_cap, "evict.test", "b", "content_b")

      large_cap.evict!

      expect(Dir.glob(File.join(cache_root, "**", "*.entry")).size).to eq(2)
    end

    it "is a no-op on a read-only store (never touches disk)" do
      # Write entries with a writable store first.
      write_entry(store, "evict.test", "a", "content_a")

      ro = described_class.new(root: cache_root, read_only: true, max_bytes: 1)
      ro.evict!

      expect(Dir.glob(File.join(cache_root, "**", "*.entry")).size).to eq(1)
    end

    it "updates mtime on disk-read hits (the cross-process LRU signal)" do
      capped = described_class.new(root: cache_root, max_bytes: 10 * 1024 * 1024)
      write_entry(capped, "evict.test", "a", "content_a")

      path = Dir.glob(File.join(cache_root, "**", "*.entry")).first
      old_mtime = File.mtime(path)

      # Wait a small amount so mtime can differ, then read via a fresh store (no in-process memo).
      sleep(0.05)
      fresh = described_class.new(root: cache_root, max_bytes: 10 * 1024 * 1024)
      fresh.fetch_or_compute(
        producer_id: "evict.test", generation_cap: :unbounded, params: { k: "a" },
        descriptor: Rigor::Cache::Descriptor.new
      ) { raise "should not be called" }

      expect(File.mtime(path)).to be > old_mtime
    end

    it "removes a shard directory the LRU pass empties, but keeps one still holding an entry" do
      capped = described_class.new(root: cache_root, max_bytes: 15)

      old_shard = File.join(cache_root, "evict.test", "aa")
      keep_shard = File.join(cache_root, "evict.test", "bb")
      FileUtils.mkdir_p(old_shard)
      FileUtils.mkdir_p(keep_shard)

      old_path = File.join(old_shard, "old.entry")
      keep_path = File.join(keep_shard, "keep.entry")
      File.write(old_path, "x" * 10)
      File.write(keep_path, "y" * 10)
      File.utime(Time.now - 60, Time.now - 60, old_path)
      File.utime(Time.now, Time.now, keep_path)

      capped.evict!

      expect(File.exist?(old_path)).to be(false)
      expect(Dir.exist?(old_shard)).to be(false)
      expect(File.exist?(keep_path)).to be(true)
      expect(Dir.exist?(keep_shard)).to be(true)
    end
  end

  describe "read_only: true (editor mode — slice 3)" do
    let(:ro_store) { described_class.new(root: cache_root, read_only: true) }

    it "exposes the flag via #read_only?" do
      expect(ro_store.read_only?).to be(true)
      expect(store.read_only?).to be(false)
    end

    it "runs the producer block on miss and returns its value without writing to disk" do
      called = 0
      result = ro_store.fetch_or_compute(
        producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor
      ) do
        called += 1
        :produced
      end

      expect(called).to eq(1)
      expect(result).to eq(:produced)
      key = descriptor.cache_key_for(producer_id: "p", params: {})
      expect(File.exist?(File.join(cache_root, "p", key[0, 2], "#{key[2..]}.entry"))).to be(false)
    end

    it "does not write the schema_version.txt marker even on a fresh root" do
      ro_store.fetch_or_compute(producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor) { :v }

      expect(File.exist?(File.join(cache_root, "schema_version.txt"))).to be(false)
    end

    it "still serves hits from disk when an existing entry is present" do
      # Warm the cache with a write-enabled store.
      store.fetch_or_compute(producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor) { :warm }

      called = 0
      result = ro_store.fetch_or_compute(
        producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor
      ) do
        called += 1
        :should_not_run
      end

      expect(called).to eq(0)
      expect(result).to eq(:warm)
    end

    it "leaves the writes counter at zero (misses still recorded so callers can detect cold runs)" do
      ro_store.fetch_or_compute(producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor) { :v }
      ro_store.fetch_or_compute(
        producer_id: "p", generation_cap: :unbounded, params: { other: 1 }, descriptor: descriptor
      ) { :w }

      stats = ro_store.stats
      expect(stats[:writes]).to eq(0)
      expect(stats[:misses]).to be > 0
    end

    it "memoises within the same instance so repeated lookups skip the producer" do
      called = 0
      2.times do
        ro_store.fetch_or_compute(producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor) do
          called += 1
          :v
        end
      end

      expect(called).to eq(1)
    end
  end

  describe "read-only marker gate (ABI safety)" do
    it "treats a stale marker as unavailable: no disk hit, no recompute writeback" do
      store.fetch_or_compute(producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor) { :warm }
      File.write(File.join(cache_root, "schema_version.txt"), "stale-marker\n")

      ro = described_class.new(root: cache_root, read_only: true)
      called = 0
      result = ro.fetch_or_compute(producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor) do
        called += 1
        :recomputed
      end

      expect(called).to eq(1)
      expect(result).to eq(:recomputed)
      # Read-only never repairs the marker, even after observing a mismatch.
      expect(File.read(File.join(cache_root, "schema_version.txt")).strip).to eq("stale-marker")
    end

    it "treats a missing marker (fresh root) as unavailable without creating the root" do
      expect(Dir.exist?(cache_root)).to be(false)

      ro = described_class.new(root: cache_root, read_only: true)
      called = 0
      result = ro.fetch_or_compute(producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor) do
        called += 1
        :produced
      end

      expect(called).to eq(1)
      expect(result).to eq(:produced)
      expect(Dir.exist?(cache_root)).to be(false)
    end
  end

  describe "disk-disabled degrade (filesystem failure)" do
    it "falls back to memo-only operation without raising when the marker cannot be established" do
      allow(FileUtils).to receive(:mkdir_p).and_raise(Errno::EACCES)

      called = 0
      result = store.fetch_or_compute(
        producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor
      ) do
        called += 1
        :produced
      end
      expect(called).to eq(1)
      expect(result).to eq(:produced)

      # Same instance, same lookup: served from the in-process memo, never re-attempts disk.
      called_again = 0
      result_again = store.fetch_or_compute(
        producer_id: "p", generation_cap: :unbounded, params: {}, descriptor: descriptor
      ) do
        called_again += 1
        :ignored
      end
      expect(called_again).to eq(0)
      expect(result_again).to eq(:produced)
    end
  end

  describe "#evict! (producer-declared generation cap, issue #151)" do
    def cache_key_path(producer_id, params)
      key = Rigor::Cache::Descriptor.new.cache_key_for(producer_id: producer_id, params: params)
      File.join(cache_root, producer_id, key[0, 2], "#{key[2..]}.entry")
    end

    # Writes `count` generations of `producer_id` under `target`, forcing a deterministic write-order mtime
    # (same-millisecond writes would otherwise tie), and returns the entry paths oldest-first.
    def write_generations(target, producer_id, count, generation_cap:)
      Array.new(count) do |i|
        target.fetch_or_compute(
          producer_id: producer_id, generation_cap: generation_cap,
          params: { i: i }, descriptor: Rigor::Cache::Descriptor.new
        ) { i }
        path = cache_key_path(producer_id, { i: i })
        stamp = Time.now - (60 - i)
        File.utime(stamp, stamp, path)
        path
      end
    end

    it "keeps only the cap a producer declared, removing the oldest generations first, " \
       "even when max_bytes is nil" do
      st = described_class.new(root: cache_root, max_bytes: nil)
      paths = write_generations(st, "whole.project", 4, generation_cap: 2)

      st.evict!

      remaining = Dir.glob(File.join(cache_root, "whole.project", "**", "*.entry"))
      expect(remaining.size).to eq(2)
      expect(remaining).to contain_exactly(paths[2], paths[3])
    end

    it "leaves a producer that declared :unbounded alone (many entries live at once)" do
      st = described_class.new(root: cache_root, max_bytes: nil)
      write_generations(st, "custom.thing", 5, generation_cap: :unbounded)

      st.evict!

      expect(Dir.glob(File.join(cache_root, "custom.thing", "**", "*.entry")).size).to eq(5)
    end

    it "leaves a producer this Store never saw declared alone (errs toward under-evicting)" do
      described_class.new(root: cache_root, max_bytes: nil)
                     .then do |st|
        write_generations(st, "whole.project", 4,
                          generation_cap: 2)
      end

      # A second Store over the same root: nothing declared `whole.project` to IT, so its compaction pass
      # has no cap to apply — the entries survive rather than being evicted on a guess.
      described_class.new(root: cache_root, max_bytes: nil).evict!

      expect(Dir.glob(File.join(cache_root, "whole.project", "**", "*.entry")).size).to eq(4)
    end

    it "rejects a fetch that declares no generation_cap at all" do
      expect do
        store.fetch_or_compute(producer_id: "whole.project", params: {}, descriptor: descriptor) { :v }
      end.to raise_error(ArgumentError, /missing keyword: :generation_cap/)

      expect do
        store.fetch_or_validate(producer_id: "whole.project", key_descriptor: descriptor) { [:v, descriptor] }
      end.to raise_error(ArgumentError, /missing keyword: :generation_cap/)
    end

    it "rejects a generation_cap that is neither a positive Integer nor :unbounded" do
      [nil, 0, -1, "2", :whatever].each do |bad|
        expect do
          store.fetch_or_compute(
            producer_id: "whole.project", generation_cap: bad, params: {}, descriptor: descriptor
          ) { :v }
        end.to raise_error(ArgumentError, /must declare generation_cap as a positive Integer/)
      end
    end

    it "rejects two different caps for one producer id in one Store" do
      store.fetch_or_compute(producer_id: "whole.project", generation_cap: 2, params: {}, descriptor: descriptor) { :v }

      expect do
        store.fetch_or_compute(
          producer_id: "whole.project", generation_cap: 4, params: { other: 1 }, descriptor: descriptor
        ) { :v }
      end.to raise_error(ArgumentError, /must declare one cap/)
    end

    describe "the caps the bundled producers declare (pre-#151 parity)" do
      it "matches the values the removed GENERATION_CAP_BY_PRODUCER allow-list carried" do
        rbs_producers = [
          Rigor::Cache::RbsEnvironment, Rigor::Cache::RbsKnownClassNames, Rigor::Cache::RbsConstantTable,
          Rigor::Cache::RbsClassTypeParamNames, Rigor::Cache::RbsClassAncestorTable
        ]
        expect(rbs_producers.map { |p| [p::PRODUCER_ID, p.generation_cap] }).to contain_exactly(
          ["rbs.environment", 2], ["rbs.known_class_names", 2], ["rbs.constant_type_table", 2],
          ["rbs.class_type_param_names", 2], ["rbs.class_ancestor_table", 2]
        )
        expect(Rigor::Analysis::RunCacheKey::RUN_DIAGNOSTICS_PRODUCER_ID).to eq("analysis.run-diagnostics")
        expect(Rigor::Analysis::RunCacheKey::GENERATION_CAP).to eq(16)
      end

      it "caps a producer whose declared cap is inherited from RbsCacheProducer" do
        st = described_class.new(root: cache_root, max_bytes: nil)
        # A whole-project producer added later: it declares nothing of its own, and inherits the base's cap
        # rather than silently escaping compaction.
        cap = Class.new(Rigor::Cache::RbsCacheProducer).generation_cap
        paths = write_generations(st, "rbs.environment", 4, generation_cap: cap)

        st.evict!

        expect(Dir.glob(File.join(cache_root, "rbs.environment", "**", "*.entry")))
          .to contain_exactly(paths[2], paths[3])
      end
    end

    it "removes a shard directory the generation-cap pass empties, but keeps one still holding a survivor" do
      st = described_class.new(root: cache_root, max_bytes: nil)
      st.send(:declare_generation_cap, "whole.project2", 1)

      old_shard = File.join(cache_root, "whole.project2", "aa")
      keep_shard = File.join(cache_root, "whole.project2", "bb")
      FileUtils.mkdir_p(old_shard)
      FileUtils.mkdir_p(keep_shard)

      old_path = File.join(old_shard, "old.entry")
      keep_path = File.join(keep_shard, "keep.entry")
      File.write(old_path, "x")
      File.write(keep_path, "y")
      File.utime(Time.now - 60, Time.now - 60, old_path)
      File.utime(Time.now, Time.now, keep_path)

      st.evict!

      expect(File.exist?(old_path)).to be(false)
      expect(Dir.exist?(old_shard)).to be(false)
      expect(File.exist?(keep_path)).to be(true)
      expect(Dir.exist?(keep_shard)).to be(true)
    end
  end

  describe "#evict! (stale temp-file cleanup)" do
    it "removes .tmp files older than the 1-hour cutoff and keeps fresh ones" do
      stale = File.join(cache_root, "p", "ab", "cdef.entry.tmp.123.deadbeef")
      fresh = File.join(cache_root, "p", "ab", "cdef.entry.tmp.456.cafebabe")
      FileUtils.mkdir_p(File.dirname(stale))
      File.write(stale, "x")
      File.write(fresh, "y")
      old_time = Time.now - ((60 * 60) + 60)
      File.utime(old_time, old_time, stale)

      described_class.new(root: cache_root, max_bytes: nil).evict!

      expect(File.exist?(stale)).to be(false)
      expect(File.exist?(fresh)).to be(true)
      expect(Dir.exist?(File.dirname(stale))).to be(true)
    end

    it "removes the shard directory when sweeping the last stale temp file empties it" do
      stale = File.join(cache_root, "p", "ef", "cdef.entry.tmp.123.deadbeef")
      FileUtils.mkdir_p(File.dirname(stale))
      File.write(stale, "x")
      old_time = Time.now - ((60 * 60) + 60)
      File.utime(old_time, old_time, stale)

      described_class.new(root: cache_root, max_bytes: nil).evict!

      expect(File.exist?(stale)).to be(false)
      expect(Dir.exist?(File.dirname(stale))).to be(false)
    end
  end
end
