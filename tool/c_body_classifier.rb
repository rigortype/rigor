# frozen_string_literal: true

# Reads a CRuby function body, as text, for the effects `tool/extract_builtin_catalog.rb` records in a catalog
# row's `c_effects`. Apart from the extractor so a spec can load it without starting an extraction.
module CBodyClassifier
  module_function

  DISPATCH_RE = /
    \b(?:
      rb_funcall\w* |
      rb_check_funcall\w* |
      num_funcall\d? |
      rb_exec_recursive\w* |
      do_coerce |
      rb_equal | rb_eql |
      rb_Float | rb_Integer | rb_String | rb_Array | rb_Hash |
      rb_to_int | rb_to_float | rb_to_str |
      rb_check_string_type |
      rb_convert_type\w* |
      rb_inspect |
      rb_method_basic_definition_p
    )\b
  /x
  COERCE_FALLBACK_RE = /\brb_num_coerce_(?:bin|cmp|relop)\b/
  BLOCK_RE = /\b(?:rb_yield\w*|rb_block_given_p|rb_iterator_p|rb_block_call\w*)\b/
  # The curated raw mutators, as patterns rather than as one alternation, because {mutates?} needs to ask
  # WHICH VALUE each one is applied to and not merely whether the body mentions it.
  RAW_MUTATORS = %w[
    rb_check_frozen\w*
    rb_str_modify\w* rb_str_resize rb_str_set_len rb_str_buf_cat\w* rb_str_buf_append
    rb_str_replace rb_str_update
    rb_ary_modify\w* rb_ary_set_len rb_ary_resize rb_ary_replace rb_ary_store rb_ary_push\w*
    rb_ary_pop rb_ary_shift rb_ary_unshift rb_ary_concat\w* rb_ary_splice rb_ary_clear
    rb_ary_delete\w* rb_ary_insert rb_ary_sort_bang
    rb_hash_modify\w* rb_hash_aset rb_hash_delete\w* rb_hash_clear
    rb_obj_taint rb_obj_freeze\w*
  ].freeze
  # Every way a C body reaches a Ruby exception. Curated rather than shaped: CRuby is full of
  # `*_error*` names that only read, print or flag an exception (`rb_errinfo`, `rb_ec_raised_p`,
  # `rb_ec_error_print`, the whole `rb_debug_*` family), and a `\w*(raise|error|fail)\w*` pattern
  # sweeps those in.
  #
  # Deliberately NOT here, because they answer a different question and folding one into this facet
  # would make it unusable in the opposite direction (#417):
  #
  # - argument coercion and arity — `rb_num2*`, `rb_check_arity`, `rb_scan_args`. Every `-1`-arity C
  #   function checks its arity; a TypeError on a bad argument is not the raise-as-validation idiom a
  #   consumer of this facet is trying to exclude.
  # - the frozen gate — `rb_check_frozen*`, which is a {RAW_MUTATORS} member and is recorded as
  #   mutation, not as raising.
  #
  # Three narrow exceptions, each checked by hand against every row it matches (#756): `Check_Type` and
  # `OBJ_INIT_COPY`, which raise on an operand of the wrong type, and `rb_struct_modify`, a frozen gate
  # kept for `Struct#[]=`: that body also raises on a bad member, through `invalid_struct_pos`, which this
  # classifier does not follow, and the other rows it matches raise directly as well.
  #
  # `spec/docs/c_effects_raises_gate_spec.rb` fails when its own list names a primitive this one misses.
  # Without that, a regeneration would drop the entries the gate requires (#4438).
  RAISERS = %w[
    rb_raise\w* rb_f_raise rb_exc_raise rb_exc_fatal
    rb_key_err_raise rb_name_err_raise rb_name_error\w* rb_enc_raise rb_enc_reg_raise
    rb_cstr_to_dbl_raise rb_invalid_str rb_must_asciicompat
    rb_sys_fail\w* rb_syserr_fail\w* rb_sys_enc_fail\w* rb_exec_fail rb_execarg_fail
    rb_eof_error rb_loaderror\w* rb_memerror rb_error_arity rb_error_frozen\w*
    rb_econv_check_error rb_num_zerodiv rb_cmperr\w*
    Check_Type OBJ_INIT_COPY rb_struct_modify
    rb_bug rb_bug_errno rb_bug_for_fatal_signal rb_async_bug_errno rb_assert_failure\w*
  ].freeze
  RAISE_RE = /\b(?:#{RAISERS.join('|')})\b/

  def classify(body_text, mutator_helpers: nil, formal_params: [])
    text = strip_comments(body_text)

    {
      block: text =~ BLOCK_RE ? true : false,
      mutate: mutates?(text, mutator_helpers, formal_params),
      coerce_fallback: text =~ COERCE_FALLBACK_RE ? true : false,
      dispatch: text =~ DISPATCH_RE ? true : false,
      raises: text =~ RAISE_RE ? true : false
    }
  end

  # A body counts as mutating self iff it applies a mutator — a curated raw one ({RAW_MUTATORS}) or a
  # recognised `mutator_helpers` member — **to one of its own formal parameters**, that parameter not
  # having been rebound earlier in the body.
  #
  # The "first argument is a live formal" rule is the whole safety net, and it has to cover BOTH sources.
  # Until #418 the raw list short-circuited ahead of it — `return true if text =~ MUTATE_RE` — so any
  # body that merely *mentioned* a raw mutator was mutating, whatever it applied it to. `rb_ary_sort` is
  # `ary = rb_ary_dup(ary); rb_ary_sort_bang(ary);`: it sorts the dup, and the receiver is untouched. The
  # rebinding guard below already detected that; it just sat on the branch the short-circuit skipped.
  #
  # Applying a mutator to a local is the ordinary build-a-new-object shape (`rb_ary_to_a` calls
  # `rb_ary_replace(dup, ary)`), and it is what separates `Array#sort` from `Array#sort!`.
  def mutates?(text, mutator_helpers, formal_params)
    calls_mutator_on_own_param?(text, RAW_MUTATORS, formal_params) ||
      calls_helper_on_own_param?(text, mutator_helpers, formal_params)
  end

  # Formal parameter names that the convention reserves for variadic-method bookkeeping (`int argc, VALUE *argv, VALUE
  # self`). The "self" position in such a signature is the final formal, not `argc` / `argv` — and only the self
  # position is what a downstream mutator helper would target. Filtering these out prevents false-positive matches on
  # `helper(argc, ...)` patterns that have nothing to do with mutation.
  VARARG_FORMAL_NAMES = %w[argc argv _argc _argv].freeze

  def calls_helper_on_own_param?(body_text, helpers, formal_params)
    on_own_param?(body_text, helpers, formal_params) { |helper| Regexp.escape(helper) }
  end

  # The {RAW_MUTATORS} arm. Its members are already regex source (`rb_ary_push\w*`), so unlike a helper
  # name they are interpolated rather than escaped.
  def calls_mutator_on_own_param?(body_text, mutators, formal_params)
    on_own_param?(body_text, mutators, formal_params) { |mutator| mutator }
  end

  # Whether the body applies any of `callees` to one of its own formal parameters as the first argument.
  def on_own_param?(body_text, callees, formal_params)
    return false if callees.nil? || callees.empty?
    return false if formal_params.nil? || formal_params.empty?

    text = strip_comments(body_text.to_s)
    (formal_params - VARARG_FORMAL_NAMES).any? do |param|
      next false if formal_param_reassigned?(text, param)

      callees.any? do |callee|
        text.match?(/\b#{yield(callee)}\s*\(\s*#{Regexp.escape(param)}\b/)
      end
    end
  end

  # Detects `<param> = ...` (excluding `==` / `>=` / `<=` / `!=`) — the C shadowing pattern that lets a body locally
  # reassign a formal parameter (`time = time_dup(time);`). When a formal is reassigned, downstream uses of the same
  # identifier no longer refer to the caller's value, so a syntactic `helper(<formal>, ...)` match would falsely imply
  # the caller's value is mutated.
  #
  # The negative lookbehind on `[.\w>]` excludes struct field initialisers (`.self = self`), arrow-deref initialisers
  # (`x->self = ...`), and identifier prefix matches (`myself = ...`) — none of those reassign the formal binding.
  def formal_param_reassigned?(text, param)
    text.match?(/(?<![.\w>])#{Regexp.escape(param)}\s*=(?![=])/)
  end

  def strip_comments(text)
    text.gsub(%r{/\*.*?\*/}m, "").gsub(%r{//[^\n]*}, "")
  end
end
