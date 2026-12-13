# frozen_string_literal: true

# Recognising rows of the source ratchet that have no column of their own, each with the column that observes it:
# a second constant or method of a site that already has a column.
module ReflectiveSpellingMatrix
  DISPATCH = "observed by the dispatch.rb#METHOD_READERS column (one site: Dispatch.dispatch)"
  LOCAL_BINDING = "observed by the local_binding/reflective_spelling.rb#of column (the names it reads from the " \
                  "seam's `Spellings` roles; one site: LocalBinding#reflective?)"
  SURFACE_WRITES = "observed by the surface_writes/verbs.rb#VISIBILITY_SETTERS column (the verb sets of one " \
                   "dispatch, `Verbs#file_verb`, read after the seam unwraps the call; one site: SurfaceWrites.rows)"
  OBSERVED_ELSEWHERE = {
    "rigor/analysis/check_rules/rebinding_block_callees/dispatch.rb#BOUND_METHOD_READERS" => DISPATCH,
    "rigor/analysis/check_rules/rebinding_block_callees/dispatch.rb#METHOD_OBJECT_CALLS" => DISPATCH,
    "rigor/analysis/check_rules/rebinding_block_callees/dispatch.rb#METHOD_WRAPPERS" => DISPATCH,
    "rigor/effects/unit_scan.rb#DEFERRED_SELECTORS" =>
      "observed by the unit_scan.rb#REFLECTIVE_SEND column (the same per-call visit; it bites only under a " \
      "catalogued per-class posture, which no row spells)",
    "rigor/inference/scope_indexer/surface_writes/locals.rb#REBINDERS" => SURFACE_WRITES,
    "rigor/inference/scope_indexer/surface_writes/verbs.rb#ALIASERS" => SURFACE_WRITES,
    "rigor/inference/scope_indexer/surface_writes/verbs.rb#ATTRIBUTE_DEFINERS" => SURFACE_WRITES,
    "rigor/inference/scope_indexer/surface_writes/verbs.rb#ATTRIBUTE_WRITERS" => SURFACE_WRITES,
    "rigor/inference/scope_indexer/surface_writes/verbs.rb#BLOCK_EVALUATORS" => SURFACE_WRITES,
    "rigor/inference/scope_indexer/surface_writes/verbs.rb#CLASS_VISIBILITY_SETTERS" => SURFACE_WRITES,
    "rigor/inference/scope_indexer/surface_writes/verbs.rb#DEFINERS" => SURFACE_WRITES,
    "rigor/inference/scope_indexer/surface_writes/verbs.rb#INSTANCE_EVALUATORS" => SURFACE_WRITES,
    "rigor/inference/scope_indexer/surface_writes/verbs.rb#MIXERS" => SURFACE_WRITES,
    "rigor/inference/scope_indexer/surface_writes/verbs.rb#REMOVERS" => SURFACE_WRITES,
    "rigor/inference/scope_indexer/surface_writes/verbs.rb#SINGLETON_DEFINERS" => SURFACE_WRITES,
    "rigor/inference/scope_indexer/surface_writes/verbs.rb#STRING_EVALUATORS" => SURFACE_WRITES,
    "rigor/reflection/local_binding/reflective_spelling.rb#CALLS" => LOCAL_BINDING,
    "rigor/reflection/local_binding/reflective_spelling.rb#CODE_EVALUATORS" => LOCAL_BINDING,
    "rigor/inference/callee_write_census.rb#SENDS" => "observed by the callee_write_census.rb#OPAQUE column",
    "rigor/inference/ivar_writer_census.rb#SINGLETON_CLASS_CALLS" =>
      "observed by the ivar_writer_census.rb#SEND_CALLS column (the same visit; only on a `singleton_class.` " \
      "receiver, which no row spells)",
    "rigor/inference/opaque_mutation.rb#METHOD_OBJECT_NAMES" => "observed by the opaque_mutation.rb#SEND_NAMES column",
    "rigor/inference/call_ladder/literal_send.rb#try_call" =>
      "observed by the call_ladder/literal_send.rb#LITERAL_SEND_SELECTORS column",
    "rigor/inference/call_ladder/top_level_def.rb#explicit_send_target?" =>
      "observed by the call_ladder/literal_send.rb#LITERAL_SEND_SELECTORS column (the `send_target` " \
      "entry reaches the top-level-def rung's explicit arm on the same literal sends)",
    "rigor/inference/last_line/self_evidence.rb#METHOD_OBJECTS" =>
      "observed by the last_line/self_evidence.rb#SENDS column (both read by `Scan#taints_file?`)",
    "rigor/inference/refine_census.rb#NAMING_CALLS" =>
      "observed by the refine_census.rb#SEND_CALLS column (both read by `string_literal_call?`)",
    "rigor/inference/repeated_or_writes.rb#METHOD_HANDLES" =>
      "observed by the repeated_or_writes.rb#DYNAMIC_SEND column (both read by `dynamic_store?`)",
    "rigor/inference/return_barrier.rb#block_call?" => "observed by the return_barrier.rb#SEND_CALLS column"
  }.freeze
end
