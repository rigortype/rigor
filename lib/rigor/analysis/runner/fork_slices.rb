# frozen_string_literal: true

require_relative "run_level_facts"

module Rigor
  module Analysis
    class Runner
      # Issue #3513 — how the fork pool cuts the file list into one slice per child, and how the coordinator
      # puts the children's drains back into file order.
      #
      # The slices balance estimated cost rather than file count. Per-file CPU is about linear in AST nodes
      # (log-log slope 0.97–1.02, docs/notes/20261104-work-multiplier-census.md), so a file's byte size is
      # the cost proxy, and {.partition} is the greedy longest-processing-time cut: largest file first, each
      # to the slice with the least bytes so far. A slice is therefore not a contiguous run of the file list,
      # and every drain whose observable order used to follow slice order is merged by file position:
      #
      # - the reporter streams, whose rows print in arrival order: a child records how long each stream
      #   was after each file ({Marks}), and {.reporter_drains} replays the entries in the order a
      #   sequential run records them;
      # - the trust refusals (#1900), drained per file in the child so the first refused path is the one
      #   `--workers 0` names;
      # - the run-scoped registrations (`disclose_once` / `emit_once`, #1051 / #1060), first-wins by
      #   `[plugin id, key]`, so the kept record is the one the earliest registering file made;
      # - the path-keyed dependency, analysis-read, analysis-disclosure and effect tables ({.in_file_order}).
      module ForkSlices
        # What a child hands back beside its {WorkerPayload}: the reporter stream lengths before its first
        # file (`start`) and, per analysed path in slice order, `[stream lengths after the file, the
        # file's trust-refusal drain, the run-scoped registrations first made while analysing it]`.
        # Marshal-clean: Integers, Strings, the refusal Hashes and the frozen registration records.
        Marks = Data.define(:start, :files)

        module_function

        # @return at most `worker_count` non-empty slices, each in `files` order, that together hold every
        #   entry of `files` exactly once. Ties (equal sizes, equal loads) keep file order and the lower
        #   slice, so the cut is a function of the file list and the sizes alone.
        # @param size_of — `path -> Integer`; {.file_size} unless a spec injects one.
        def partition(files, worker_count, size_of: method(:file_size))
          count = [worker_count, files.size].min
          return [] unless count.positive?

          loads = Array.new(count, 0)
          members = Array.new(count) { [] }
          sized = files.each_with_index.map { |path, index| [size_of.call(path), index] }
          sized.sort_by { |size, index| [-size, index] }.each do |size, index|
            slot = (0...count).min_by { |candidate| [loads[candidate], members[candidate].size, candidate] }
            loads[slot] += size
            members[slot] << index
          end
          members.map { |indexes| indexes.sort.map { |index| files[index] } }
        end

        # A file that vanished or cannot be stat'ed between listing and partition costs nothing in the cut
        # and is still analysed; its own analysis reports whatever is wrong with it.
        def file_size(path)
          File.size(path)
        rescue SystemCallError, IOError
          0
        end

        # Child side (and the parent's re-analysis of a dead child's files): analyses `slice` in order
        # through `session`, recording the {Marks}.
        # @return `[results by path, marks]`
        def analyze(session, slice)
          start = stream_lengths(session.reporter_snapshot)
          seen = session.drain_run_disclosures.to_set { |record| registration_identity(record) }
          files = {}
          results = slice.to_h do |path|
            diagnostics = session.analyze(path)
            files[path] = [stream_lengths(session.reporter_snapshot), session.drain_trust_refusals,
                           fresh_registrations(session, seen)]
            [path, diagnostics]
          end
          [results, Marks.new(start: start, files: files)]
        end

        # The registrations `session` holds that `seen` does not, now added to it.
        def fresh_registrations(session, seen)
          session.drain_run_disclosures.select { |record| seen.add?(registration_identity(record)) }
        end

        def registration_identity(record)
          [record[:plugin_id], record[:key]]
        end

        # Parent side: the reporter drains of `entries` (`[[payload, marks], …]`, in slice order) cut into
        # what each child held before its first file, what each file added, and what the harvest added
        # after its last file, ordered as a sequential run records them: every prefix, then the files in
        # `files` order, then every suffix. Each element is a drained-shaped Hash for
        # {RunLevelFacts.absorb_reporters}, whose record-time dedup collapses the copies.
        def reporter_drains(files, entries)
          prefixes = []
          suffixes = []
          by_path = {}
          entries.each do |payload, marks|
            snapshot = payload.reporters || {}
            previous = marks.start
            prefixes << cut(snapshot, nil, previous)
            marks.files.each do |path, (lengths, _refusals, _registrations)|
              by_path[path] = cut(snapshot, previous, lengths)
              previous = lengths
            end
            suffixes << cut(snapshot, previous, nil)
          end
          prefixes + files.filter_map { |path| by_path[path] } + suffixes
        end

        # Parent side: every refusal drain in the order `--workers 0` makes the reads: the files in `files`
        # order, then each entry's harvest-time residue in entry order.
        def refusal_drains(files, entries)
          per_file(files, entries, 1) + entries.map { |payload, _marks| payload.refusals }
        end

        # Parent side: the run-scoped registration lists in the order `--workers 0` makes them: what each
        # file first registered, in `files` order, then each entry's whole table (anything registered at
        # harvest; the rest is already merged and drops as a duplicate). The registrations made before the
        # fork were merged off the parent before any of these.
        def registration_drains(files, entries)
          per_file(files, entries, 2) + entries.map { |payload, _marks| payload.disclosures }
        end

        # Field `slot` of each file's {Marks} row, in `files` order; a file no entry analysed has none.
        def per_file(files, entries, slot)
          by_path = {}
          entries.map(&:last).each { |marks| marks.files.each { |path, row| by_path[path] = row[slot] } }
          files.filter_map { |path| by_path[path] }
        end

        # `tables` (path-keyed Hashes) merged with their keys in `files` order; a key outside `files` keeps
        # its arrival order after them.
        def in_file_order(files, tables)
          merged = tables.each_with_object({}) { |table, all| all.merge!(table || {}) }
          ordered = files.each_with_object({}) { |path, out| out[path] = merged.delete(path) if merged.key?(path) }
          ordered.merge!(merged)
        end

        # Each reporter stream's length: an Integer for a flat stream, `{stream => Integer}` for a reporter
        # with several ({RbsExtended::Reporter#snapshot}).
        def stream_lengths(snapshot)
          snapshot.transform_values do |streams|
            streams.is_a?(Hash) ? streams.transform_values { |entries| Array(entries).size } : Array(streams).size
          end
        end

        # The entries of `snapshot` between two {.stream_lengths} readings; nil means the stream's start or
        # end.
        def cut(snapshot, from, to)
          RunLevelFacts::REPORTERS.each_with_object({}) do |name, drained|
            next unless snapshot.key?(name)

            streams = snapshot[name]
            drained[name] =
              if streams.is_a?(Hash)
                streams.to_h do |stream, entries|
                  [stream, range(entries, from&.dig(name, stream), to&.dig(name, stream))]
                end
              else
                range(streams, from&.fetch(name, nil), to&.fetch(name, nil))
              end
          end
        end

        def range(entries, from, to)
          list = Array(entries)
          list[(from || 0)...(to || list.size)] || []
        end
      end
    end
  end
end
