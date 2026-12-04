# frozen_string_literal: true

require_relative "dependency_recorder"
require_relative "../memo_audit"

module Rigor
  module Analysis
    # ADR-134 WD5 — the carrying cache: a keyed memo whose hit leaves an ADR-46 recording holding what its miss
    # filed (invariant I6). {fetch}, or the pair {hit?} and {store} it is made of, is the sole reader and writer of a
    # table it serves.
    #
    # A miss under a recording runs in an ADR-84 capture window ({DependencyRecorder.carry}) and stores the window's
    # read set beside the value; a hit replays it ({DependencyRecorder.serve}) into the consumer's accumulator and
    # into every capture window open around the hit. Without that, a memo that files a dependency edge only while it
    # computes answers a hit with no edge: harmless while every hit is for the consumer that computed the entry and
    # no window is open, and a stale answer otherwise, because the run-wide return memo replays the read set of the
    # window a hit happened in into every other file it serves (#1654), and a run-scoped memo is hit from other
    # files directly.
    #
    # An entry stored with nothing recording carries no read set. Under a recording it is a miss, and is computed
    # again in a window.
    #
    # The read sets live in the table itself, under {READ_SETS}, so a table costs no object more than it did until a
    # recording stores into it, and a run that records nothing pays one integer test per call
    # ({DependencyRecorder.active?}).
    module CarryingCache
      # The key a table's read sets are stored under: `key => ReadSet`, for the entries a recording stored.
      READ_SETS = Object.new.freeze

      module_function

      # The value `table` holds for `key`, computed by the block on a miss. `label` names the memo to the memo
      # audit ({MemoAudit.check}, {MemoAudit.key_audit}), and `context` is the part of the entry's name the key does
      # not hold (the class a per-class table belongs to); it is passed apart so an audit that is off allocates
      # nothing.
      def fetch(table, key, label, context = nil, &)
        return MemoAudit.check(label, table[key], context, key, &) if hit?(table, key)

        store(table, key) { MemoAudit.key_audit(label, &) }
      end

      # Whether `table` holds an entry for `key` that may be served here, having filed the entry's read set when it
      # may. False for an entry stored with nothing recording when this thread records: the caller computes it again
      # through {store}. For a cache whose hit and miss cannot be one block ({fetch}); the caller reads `table[key]`
      # itself, and runs its memo audit after this.
      def hit?(table, key)
        return false unless table.key?(key)

        !DependencyRecorder.active? || DependencyRecorder.serve(table[READ_SETS]&.[](key))
      end

      # Computes the block's value as `table`'s entry for `key`, stores it, with the read set of its computation
      # when this thread records, and returns it.
      def store(table, key, &)
        return table[key] = yield unless DependencyRecorder.active? && DependencyRecorder.recording?

        value, read_set = DependencyRecorder.capture(&)
        (table[READ_SETS] ||= read_sets_like(table))[key] = read_set
        table[key] = value
      end

      # Drops `table`'s entry for `key` and its read set: for an answer {store} kept whose reads depended on where it
      # was asked as well as on `key`, which a later ask then computes again instead of carrying a partial read set.
      def forget(table, key)
        table.delete(key)
        table[READ_SETS]&.delete(key)
        nil
      end

      def read_sets_like(table)
        table.compare_by_identity? ? {}.compare_by_identity : {}
      end
      private_class_method :read_sets_like
    end
  end
end
