# frozen_string_literal: true

require "spec_helper"
# Issue #727: rigor-ffi contributes ffi_* DSL methods to Rigor::Plugin::Base.
# Explicitly requiring it ensures the public API snapshot is order-independent
# regardless of whether spec/integration loaded FFI plugins in the same process.
require File.expand_path("../../plugins/rigor-ffi/lib/rigor-ffi", __dir__)

# Drift tests for the public API surface ADR-2 § "Public API
# Declaration" expects plugin authors to depend on. The
# `Snapshots` module below pins the public method set for each
# namespace; any addition / removal / arity change has to update
# the snapshot in the same commit. The spec catches accidental
# signature changes before plugin authors notice in the wild.
#
# Snapshot format per method:
#
#   "name(kind1:param1,kind2:param2,...)"
#
# Param `kind` is what `Method#parameters` returns:
# `req` (positional required), `opt` (positional optional),
# `rest` (splat), `key` (keyword), `keyreq` (keyword required),
# `keyrest` (kwsplat), `block` (`&block`).
#
# When you change a public method on purpose, update the matching
# snapshot below in the same commit.
module PublicApiDriftSnapshots # rubocop:disable Metrics/ModuleLength
  # ADR-128 — the plugin-facing interfaces (`sig/rigor/plugin/interfaces.rbs`) are the promise: a method is public
  # plugin API only if `Plugin::Base`, one of these interfaces or a listed public namespace declares it. Adding a
  # member is an API promise and needs ADR-128's admission rule (a plugin needs it, and its contract can be stated
  # without an engine-internal type or a hidden uncertainty direction). The bundled plugins are gated against these
  # lists by `spec/support/plugin_boundary.rb`.
  PLUGIN_INTERFACE_MEMBERS = {
    "Rigor::Plugin::_Scope" => %w[environment local self_type source_path type_of with_local],
    "Rigor::Plugin::_Environment" => %w[nominal_for_name rbs_module?],
    "Rigor::Plugin::_Services" => %w[configuration fact_store reflection type],
    "Rigor::Plugin::_FactStore" => %w[publish read],
    "Rigor::Plugin::_Configuration" => %w[paths]
  }.freeze

  # An internal change detector, NOT a promise. `Rigor::Scope` is an engine class (ADR-50 WD1): these ~200 methods
  # are pinned so a signature change is deliberate and reviewable, but a plugin may rely only on the
  # `Rigor::Plugin::_Scope` members above. A change here needs no plugin-API release note; a change to the
  # interface snapshot does (ADR-128 WD6).
  SCOPE_INSTANCE = %w[
    ==(req:other)
    ambiguous_ancestor_resolutions(req:subclass_qualified,req:raw_ancestor)
    ancestor_name_candidates(req:subclass_qualified,req:raw_ancestor)
    at_raise_edge(req:sources,key:retried)
    at_raise_edge_facts(req:sources)
    bindable_top_level_def_for(req:method_name)
    block_self_narrowing_unknown?(req:call_node)
    block_self_unknown()
    block_self_unknown?()
    bot_guard_classes()
    bot_guard_classes_for(req:kind,req:name)
    bound_constant_names(req:name)
    class_cvars()
    class_cvars_for(req:class_name)
    class_ivars()
    class_ivars_for(req:class_name)
    constant_narrowing(req:key)
    constant_narrowings()
    constant_sources()
    construction_fact?(req:name,opt:fact)
    construction_facts()
    cvar(req:name)
    cvars()
    data_member_layout(req:class_name)
    data_member_layouts()
    declaration_sourced()
    declaration_sourced?(req:kind,req:name)
    declaration_sourced_global_copies(req:name)
    declared_class?(req:class_name)
    declared_refinements()
    declared_types()
    def_node_slot(req:class_name,req:method_name,opt:kind)
    discovered_class_sources()
    discovered_classes()
    discovered_def_nodes()
    discovered_def_sources()
    discovered_deferred_ranges()
    discovered_extends()
    discovered_global_write_census()
    discovered_includes()
    discovered_method?(req:class_name,req:method_name,req:kind)
    discovered_method_through_ancestors?(req:class_name,req:method_name,req:kind,key:name_memo)
    discovered_method_visibilities()
    discovered_method_visibility(req:class_name,req:method_name,key:singleton)
    discovered_methods()
    discovered_parameter_envelopes()
    discovered_prepends()
    discovered_refinements()
    discovered_singleton_def_nodes()
    discovered_singleton_def_sources()
    discovered_superclasses()
    discovery()
    doubt_forgotten_match_globals(req:names)
    doubt_match_globals()
    dynamic_origin(req:node)
    dynamic_origins()
    enqueue_ancestors(req:current,req:queue,req:name_memo,key:mixins)
    entering_block_without_back_edge_marks(req:block_node)
    entering_opaque_block()
    entering_self_preserving_block()
    environment()
    eql?(req:other)
    evaluate(req:node,key:tracer)
    external_ancestor_name_candidates(req:class_name,key:name_memo,key:mixins)
    fact_store()
    facts_for(key:target,key:bucket)
    falsey_edge_members(req:node)
    forget_error_info()
    forget_gated_match_globals()
    forget_guard_narrowing_of(req:kind,req:name)
    forget_guard_narrowings()
    forget_last_line()
    forget_last_status()
    forget_match_globals()
    forgotten_match_doubts()
    global(req:name)
    globals()
    gradual_narrowing?(req:name)
    gradual_narrowing_names()
    guard_narrowed?()
    guard_narrowed_ivar?(req:name)
    guard_records()
    hash()
    header_anchors()
    in_effect_refinements(req:node,opt:declared)
    in_source_constants()
    includes_of(req:class_name)
    indexed_narrowing(req:receiver_kind,req:receiver_name,req:key)
    indexed_narrowings()
    inferred_param?(req:name)
    instance_def_shadows_call?(req:class_name,req:method_name,req:call_node)
    ivar(req:name)
    ivar_origin(req:name)
    ivar_origins()
    ivars()
    join(req:other)
    known_user_class?(req:name)
    last_line_bound?()
    last_line_closure?()
    lexical_nesting()
    local(req:name)
    local_constant_names()
    local_facts(req:name,key:bucket)
    local_origin(req:name)
    local_origins()
    locals()
    match_data_global?(req:name)
    match_frame()
    match_globals_bound?()
    match_rebinding_closure?(key:keep)
    method_chain_narrowing(req:receiver_kind,req:receiver_name,req:method_name)
    method_chain_narrowings()
    module_function_def?(req:class_name,req:def_node)
    module_function_row_def?(req:def_node,req:owner)
    opaque_block_self()
    opaque_block_self?()
    optimistic_ivar(req:name,key:report)
    optimistic_ivar_miss(req:name)
    optimistic_ivars()
    optimistic_local(req:name,key:report)
    optimistic_local_miss(req:name)
    optimistic_locals()
    optimistic_origin(req:node,key:report)
    optimistic_origins()
    ownerless_definition?(req:method_name,key:top_level)
    param_inferred_types()
    parameter_envelopes_of(req:class_name)
    plugin_typed_call?(req:node)
    plugin_typed_calls()
    prepends_of(req:class_name)
    program_globals()
    project_method_name?(req:method_name)
    published_constant?(req:name,key:rooted)
    published_constant_cvars_for(req:class_name)
    published_constant_ivars_for(req:class_name)
    published_constant_names()
    published_constant_sourced()
    published_constant_sourced?(req:kind,req:name)
    range_narrowing_names()
    record_class_existence(req:class_name)
    record_constant_dependency(req:name)
    record_dynamic_origin(req:node,req:cause)
    record_falsey_edge(req:node,req:members)
    record_optimistic_origin(req:node,req:cause)
    record_plugin_typed_call(req:node)
    record_sequence_doubt(req:node)
    record_void_origin(req:node,req:origin)
    refinement_block_self?()
    repeated_or_write?(req:node)
    repeated_or_writes()
    report_doubts()
    run_generation()
    seed_declaration_sourced_global(req:name,req:type)
    seed_declaration_sourced_ivar(req:name,req:type)
    self_type()
    sequence_doubt?(req:node)
    sequence_doubts()
    sequence_doubts?()
    shadowing_constant_names(req:name)
    singleton_class_body()
    singleton_class_body?()
    singleton_def_for(req:class_name,req:method_name)
    singleton_def_shadows_call?(req:class_name,req:method_name,req:call_node)
    singleton_def_through_ancestors(req:class_name,req:method_name,key:name_memo)
    singleton_extends_of(req:class_name)
    source_path()
    struct_fold_safe?(req:name)
    struct_fold_safe_locals()
    struct_member_layout(req:class_name)
    struct_member_layouts()
    subclassing_opacity()
    superclass_of(req:class_name)
    top_level_def_for(req:method_name)
    toplevel?()
    toplevel_def_ambiguity(req:method_name)
    type_of(req:node,key:tracer)
    untyped_error_info()
    untyped_last_line()
    untyped_last_status()
    untyped_match_globals()
    user_def_for(req:class_name,req:method_name)
    user_def_site_for(req:class_name,req:method_name)
    user_def_through_ancestors(req:class_name,req:method_name,key:name_memo)
    user_instance_def_owners(req:method_name)
    user_method_return(req:def_node,req:receiver,req:arg_types,key:positionals_unknown)
    user_singleton_def_site_for(req:class_name,req:method_name)
    void_origin(req:node)
    void_origins()
    walked_block_self_unknown?()
    with_block_self_type(req:type,key:keeps_unknown)
    with_block_self_unknown(req:flag)
    with_bot_guard_classes(req:kind,req:name,req:class_names)
    with_constant_narrowing(req:key,req:type,req:pre_guard)
    with_construction_fact(req:name,req:fact)
    with_cvar(req:name,req:type)
    with_cvar_copy(req:name,req:type,req:copy)
    with_declaration_sourced_local(req:name,req:type)
    with_declared_refinements(req:names)
    with_discovery(req:index)
    with_exact_surface(req:name)
    with_fact(req:fact)
    with_global(req:name,req:type)
    with_global_copy_marks(req:name,req:globals)
    with_gradual_narrowing_mark(req:name)
    with_guarded_global(req:name,req:type,req:pre_guard,key:record)
    with_guarded_ivar(req:name,req:type,req:pre_guard)
    with_indexed_narrowing(req:receiver_kind,req:receiver_name,req:key,req:type)
    with_inferred_param_mark(req:name)
    with_isolated_side_tables()
    with_ivar(req:name,req:type)
    with_ivar_origin(req:name,req:cause)
    with_lexical_nesting(req:chain)
    with_local(req:name,req:type)
    with_local_declaration_mark(req:name)
    with_local_origin(req:name,req:cause)
    with_match_frame(req:body,opt:parameters)
    with_method_chain_narrowing(req:receiver_kind,req:receiver_name,req:method_name,req:type)
    with_mutated_local(req:name,req:type)
    with_optimistic_ivar(req:name,req:cause,key:miss)
    with_optimistic_local(req:name,req:cause,key:miss)
    with_popped_element_mark(req:name)
    with_published_constant_mark(req:kind,req:name)
    with_range_narrowing_mark(req:name)
    with_rejoined_locals(req:bindings)
    with_repeated_or_writes(req:nodes)
    with_report_doubt(req:ref,rest:reasons)
    with_self_type(req:type)
    with_singleton_class_body(req:flag)
    with_source_path(req:path)
    with_struct_fold_safe(req:locals)
    without_constant_narrowing(req:key)
    without_constant_narrowings_named(req:name)
    without_indexed_narrowing(req:receiver_kind,req:receiver_name,req:key)
    without_indexed_narrowings_for(req:receiver_kind,req:receiver_name)
    without_inferred_param_mark(req:name)
    without_ivar_guard(req:name)
    without_local_declaration_marks(req:name)
    without_method_chain_narrowing(req:receiver_kind,req:receiver_name,req:method_name)
    without_method_chain_narrowings_for(req:receiver_kind,req:receiver_name)
    without_report_doubt(req:ref)
  ].freeze

  SCOPE_SINGLETON = %w[empty(key:environment,key:source_path)].freeze

  ENVIRONMENT_INSTANCE = %w[
    analyzer_gem_line_mismatch?(req:gem_name)
    attach_reporters!(keyreq:rbs_extended_reporter,keyreq:boundary_cross_reporter)
    boundary_cross_reporter()
    class_known?(req:name)
    class_ordering(req:lhs,req:rhs)
    class_registry()
    constant_for_name(req:name)
    dependency_source_index()
    global_for_name(req:name,key:builtin)
    hkt_registry()
    hkt_scan_failure()
    missing_rbs_gem_owner(req:root_constant_name)
    name_scope()
    nominal_for_name(req:name)
    plugin_registry()
    prepare_for_typing!()
    project_patched_methods()
    rbs_collection_root()
    rbs_extended_reporter()
    rbs_loader()
    rbs_module?(req:name)
    reflection()
    reporters()
    singleton_extended_modules(req:name)
    singleton_for_name(req:name)
    source_rbs_synthesis_reporter()
    synthetic_method_index()
  ].freeze

  ENVIRONMENT_SINGLETON = [
    "default()",
    "for_project(key:root,key:libraries,key:signature_paths,key:cache_store," \
    "key:plugin_registry,key:dependency_source_index,key:rbs_extended_reporter," \
    "key:boundary_cross_reporter,key:source_rbs_synthesis_reporter," \
    "key:bundler_bundle_path,key:bundler_auto_detect," \
    "key:bundler_lockfile,key:rbs_collection_lockfile,key:rbs_collection_auto_detect," \
    "key:synthetic_method_index,key:project_patched_methods,key:source_files,key:locked_gems," \
    "key:required_features,key:core_root,key:paths,key:exclude_patterns,key:exclude_base,key:eager)",
    "project_signature_root_candidates(req:signature_paths)",
    "project_signature_roots(req:signature_paths,key:root)"
  ].freeze

  REFLECTION_SINGLETON = %w[
    ancestry_reaches(req:class_name,req:ancestor_names,keyreq:kind,keyreq:scope)
    class_declarations_in(req:root,block:on_call)
    class_known?(req:class_name,key:scope)
    class_ordering(req:lhs,req:rhs,key:scope)
    class_type_param_names(req:class_name,key:scope,key:environment)
    constant_type_for(req:constant_name,key:scope)
    discovered_class?(req:class_name,key:scope)
    discovered_method?(req:class_name,req:method_name,key:kind,key:scope)
    implicit_tail_definers(req:method_name,keyreq:scope)
    instance_definition(req:class_name,key:scope,key:environment)
    instance_method_definition(req:class_name,req:method_name,key:scope,key:environment)
    lexical_nesting_chain(req:scope)
    method_definers(req:class_name,req:method_name,keyreq:kind,keyreq:scope,key:sites)
    nominal_for_name(req:class_name,key:scope)
    project_declared_class?(req:class_name,key:scope,key:environment)
    project_method_defined(req:class_name,req:method_name,keyreq:kind,keyreq:source,keyreq:scope)
    rbs_class_known?(req:class_name,key:scope,key:environment)
    rbs_method_defined(req:class_name,req:method_name,keyreq:kind,keyreq:scope)
    resolve_constant_path_name(req:name,req:scope,block:known)
    resolve_constant_type(req:name,key:scope,key:rooted,key:caller_derived)
    singleton_definition(req:class_name,key:scope,key:environment)
    singleton_for_name(req:class_name,key:scope)
    singleton_method_definition(req:class_name,req:method_name,key:scope,key:environment)
  ].freeze

  # `Rigor::Reflection::ClassDeclaration` — the value `Reflection.class_declarations_in` returns (#2708), so a plugin
  # reads a class header's qualified name, `Module.nesting` and `Prism::ClassNode` without the engine's walk context.
  CLASS_DECLARATION_INSTANCE = %w[
    name()
    nesting()
    node()
  ].freeze

  CLASS_DECLARATION_SINGLETON = %w[
    [](rest:)
    inspect()
    members()
    new(rest:)
  ].freeze

  # `Rigor::Reflection::DeclaredCall` — the value `Reflection.class_declarations_in` yields per call (#2708).
  DECLARED_CALL_INSTANCE = %w[
    node()
    owner()
  ].freeze

  DECLARED_CALL_SINGLETON = CLASS_DECLARATION_SINGLETON

  # `Rigor::Trinary` — the value `Reflection.project_method_defined` returns (ADR-128 WD1), so a plugin reads it
  # with `yes?` / `no?` / `maybe?` and combines it with `and` / `or` / `negate`.
  TRINARY_INSTANCE = %w[
    ==(req:other)
    and(req:other)
    eql?(req:other)
    hash()
    inspect()
    maybe?()
    negate()
    no?()
    or(req:other)
    to_s()
    value()
    yes?()
  ].freeze

  TRINARY_SINGLETON = %w[
    from_symbol(req:symbol)
    maybe()
    no()
    yes()
  ].freeze

  # Issue #3322 — the `dynamic_return` answer `Plugin::Base#optimistic_nil_free` returns.
  OPTIMISTIC_RETURN_INSTANCE = %w[type()].freeze
  OPTIMISTIC_RETURN_SINGLETON = %w[
    [](rest:)
    inspect()
    members()
    new(rest:)
    unwrap(req:answer)
  ].freeze

  PLUGIN_SINGLETON = %w[
    ids_for_gem(req:gem_name)
    record_gem_registration(req:gem_name,req:ids)
    register(req:plugin_class)
    registered()
    registered_for(req:id)
    restore_gem_registration(req:gem_name,req:loaded_from)
    unregister!(opt:id)
  ].freeze

  PLUGIN_BASE_INSTANCE = %w[
    cache_for(req:producer_id,key:params,key:descriptor)
    config()
    declared_members(req:class_name)
    diagnostic(req:node,keyreq:path,keyreq:message,key:severity,key:rule,key:location)
    diagnostics_for(req:violations,keyreq:path,key:node)
    diagnostics_for_file(keyreq:path,keyreq:scope,keyreq:root)
    disclose_once(req:key,keyreq:message,key:severity,key:rule)
    dynamic_return_admits?(keyreq:call_node,keyreq:scope,keyreq:receiver_type)
    dynamic_return_answer(keyreq:call_node,keyreq:scope,keyreq:receiver_type)
    dynamic_return_type(keyreq:call_node,keyreq:scope,keyreq:receiver_type)
    effect_ancestry()
    effect_attributions()
    effect_edges()
    effect_entry_points()
    effect_labels()
    emit_once(req:key,req:diagnostics)
    init(req:services)
    io_boundary()
    manifest()
    narrowing_facts_for(keyreq:call_node,keyreq:scope)
    node_rule_diagnostics(keyreq:path,keyreq:scope,keyreq:root)
    optimistic_nil_free(req:type)
    parse_source(req:source,key:path)
    plugin_entry()
    prepare(req:services)
    producer_error(req:id)
    producer_value(req:id,key:params)
    protocol_contracts()
    read_fact(keyreq:plugin_id,keyreq:name)
    run_disclosure_records()
    services()
    signature_paths()
    template_units_for_file(keyreq:path,keyreq:source)
    template_units_pass_started()
  ].freeze

  # ADR-30 / issue #727: `ffi_binding_recognizer` and `ffi_binding_recognizers` are defined on
  # Rigor::Plugin::Base by the `rigor-ffi` plugin as public extension points for FFI-based
  # sub-plugins (e.g., rigor-rbnacl, rigor-sassc) to register custom binding recognizers.
  PLUGIN_BASE_SINGLETON = %w[
    dynamic_return(key:receivers,key:methods,key:file_methods,block:block)
    dynamic_returns()
    ffi_binding_recognizer(req:name,block:&)
    ffi_binding_recognizers()
    manifest(keyrest:fields)
    narrowing_facts(keyreq:methods,block:block)
    narrowing_facts_rules()
    node_file_context(block:block)
    node_file_context_block()
    node_rule(req:node_type,block:block)
    node_rules()
    producer(req:id,key:watch,key:serialize,key:deserialize,key:generation_cap,block:block)
    producers()
    suggest(req:name,req:candidates)
  ].freeze

  PLUGIN_MANIFEST_INSTANCE = %w[
    ==(req:other)
    additional_initializers()
    block_as_methods()
    config_defaults()
    config_schema()
    consumes()
    description()
    effect_ancestry()
    effect_attributions()
    effect_discharge_allowed?()
    effect_edges()
    effect_entry_points()
    effect_labels()
    effect_owner()
    effect_root()
    effects?()
    eql?(req:other)
    hash()
    heredoc_templates()
    hkt_definitions()
    hkt_registrations()
    id()
    nested_class_templates()
    open_receivers()
    owns_receivers()
    per_invocation_classes()
    per_invocation_non_action_macros()
    produces()
    protocol_contracts()
    rbs_complete_ancestors()
    rbs_complete_extends()
    signature_paths()
    source_rbs_synthesizer()
    target_gems()
    template_globs()
    to_h()
    trait_registries()
    type_node_resolvers()
    validate_config(req:config)
    version()
  ].freeze

  PLUGIN_MANIFEST_CONSUMPTION_INSTANCE = %w[
    name()
    optional()
    plugin_id()
  ].freeze

  PLUGIN_SERVICES_INSTANCE = %w[
    cache_store()
    configuration()
    fact_store()
    io_boundary_for(req:plugin_id)
    reflection()
    trust_policy()
    type()
  ].freeze

  PLUGIN_REGISTRY_INSTANCE = %w[
    additional_initializers()
    any_load_errors?()
    blueprints()
    contracts_for_path(req:path)
    contribution_index()
    effect_contributions()
    empty?()
    find(req:id)
    hkt_overlay_registry()
    ids()
    load_errors()
    node_rule_walk()
    open_receiver?(req:class_name)
    open_receivers()
    per_invocation_class?(req:class_name)
    per_invocation_classes()
    per_invocation_non_action_macros(req:class_name)
    plugins()
    protocol_contracts()
    rbs_complete_ancestor?(req:class_name)
    rbs_complete_ancestors()
    rbs_complete_extends()
    rbs_complete_extends?(req:class_name)
    resolved_gem_paths()
    signature_paths()
    source_rbs_synthesizers()
    type_node_resolvers()
  ].freeze

  PLUGIN_TYPE_NODE_RESOLVER_INSTANCE = %w[resolve(req:node,req:scope)].freeze

  PLUGIN_MACRO_BLOCK_AS_METHOD_INSTANCE = %w[
    ==(req:other)
    eql?(req:other)
    hash()
    lexical_self?()
    matches_instance_receivers?()
    method_names()
    named_instance_binding?()
    receiver_constraint()
    refinements()
    self_type()
    self_type_name()
    singleton_binding?()
    to_h()
  ].freeze

  PLUGIN_MACRO_HEREDOC_TEMPLATE_INSTANCE = %w[
    ==(req:other)
    class_level_emit()
    emit()
    eql?(req:other)
    hash()
    method_name()
    receiver_constraint()
    symbol_arg_position()
    to_h()
  ].freeze

  PLUGIN_MACRO_HEREDOC_TEMPLATE_EMIT_INSTANCE = %w[
    ==(req:other)
    eql?(req:other)
    hash()
    name()
    returns()
    returns_from_arg()
    to_h()
  ].freeze

  PLUGIN_MACRO_HEREDOC_TEMPLATE_RETURNS_FROM_ARG_INSTANCE = %w[
    ==(req:other)
    eql?(req:other)
    fact()
    hash()
    plugin_id()
    position()
    to_h()
  ].freeze

  PLUGIN_MACRO_TRAIT_REGISTRY_INSTANCE = %w[
    ==(req:other)
    always_included()
    eql?(req:other)
    hash()
    method_name()
    module_for(req:symbol)
    modules_by_symbol()
    receiver_constraint()
    symbol_arg_position()
    to_h()
  ].freeze

  # #392 — the template-unit seam's one new public value object. Pinned like every other shipped manifest
  # / hook carrier: a plugin gem is authored against these names.
  PLUGIN_TEMPLATE_UNIT_INSTANCE = %w[
    ==(req:other)
    digest(opt:fallback_transform_id)
    eql?(req:other)
    hash()
    ivar_seeds()
    line_map()
    locals()
    logical_name()
    path()
    ruby_source()
    self_type()
    suppressed_rules()
    template_line(req:ruby_line)
    to_h()
    transform_id()
    unit_key()
  ].freeze

  PLUGIN_MACRO_NESTED_CLASS_TEMPLATE_INSTANCE = %w[
    ==(req:other)
    block_method()
    eql?(req:other)
    hash()
    inner_arg_position()
    inner_reader()
    receiver_constraint()
    symbol_arg_position()
    to_h()
    variant_method()
  ].freeze

  PLUGIN_BLUEPRINT_INSTANCE = %w[
    config()
    klass_name()
    materialize(keyreq:services)
  ].freeze

  PLUGIN_TRUST_POLICY_INSTANCE = %w[
    allow_read?(req:path)
    allow_url?(req:url)
    allowed_read_roots()
    allowed_url_hosts()
    gem_trusted?(req:name)
    network_allowed?()
    network_policy()
    to_h()
    trusted_gems()
  ].freeze

  PLUGIN_FACT_STORE_INSTANCE = %w[
    each_fact(block:&)
    publish(keyreq:plugin_id,keyreq:name,keyreq:value)
    published?(keyreq:plugin_id,keyreq:name)
    read(keyreq:plugin_id,keyreq:name)
  ].freeze

  PLUGIN_FACT_STORE_FACT_INSTANCE = %w[
    name()
    plugin_id()
    value()
  ].freeze

  PLUGIN_IO_BOUNDARY_INSTANCE = %w[
    cache_descriptor()
    directory?(req:path)
    file?(req:path)
    glob(req:root,req:pattern)
    list_directory(req:path)
    list_directory_kinds(req:path)
    open_url(req:url)
    plugin_id()
    policy()
    read_file(req:path)
    refusal_summary()
    replay(req:descriptor)
  ].freeze

  FLOW_CONTRIBUTION_INSTANCE = %w[
    ==(req:other)
    effects()
    empty?()
    eql?(req:other)
    exceptional()
    falsey_facts()
    hash()
    invalidations()
    mutations()
    post_return_facts()
    provenance()
    return_type()
    role_conformance()
    to_element_list()
    to_h()
    truthy_facts()
  ].freeze

  FLOW_CONTRIBUTION_MERGE_RESULT_INSTANCE = %w[
    conflict?()
    conflicts()
    effects()
    empty?()
    exceptional()
    falsey_facts()
    invalidations()
    mutations()
    post_return_facts()
    provenances()
    return_type()
    role_conformance()
    to_h()
    truthy_facts()
  ].freeze

  FLOW_CONTRIBUTION_MERGER_SINGLETON = %w[
    merge(req:contributions)
    tier_for(req:provenance)
  ].freeze

  FLOW_CONTRIBUTION_FACT_INSTANCE = %w[
    negative()
    negative?()
    target()
    target_kind()
    target_name()
    type()
  ].freeze

  TYPE_NODE_IDENTIFIER_INSTANCE = %w[name()].freeze

  TYPE_NODE_GENERIC_INSTANCE = %w[args() head()].freeze

  TYPE_NODE_INTEGER_LITERAL_INSTANCE = %w[value()].freeze

  TYPE_NODE_RANGE_LITERAL_INSTANCE = %w[value()].freeze

  TYPE_NODE_SYMBOL_LITERAL_INSTANCE = %w[value()].freeze

  TYPE_NODE_STRING_LITERAL_INSTANCE = %w[value()].freeze

  TYPE_NODE_INDEXED_ACCESS_INSTANCE = %w[
    key()
    receiver()
  ].freeze

  TYPE_NODE_UNION_INSTANCE = %w[nodes()].freeze

  TYPE_NODE_NAME_SCOPE_INSTANCE = %w[
    class_context()
    resolver()
    type_alias_table()
  ].freeze

  TYPE_NODE_RESOLVER_CHAIN_INSTANCE = %w[
    resolve(req:node,req:scope)
    resolvers()
  ].freeze

  # Drift-pinned namespaces that still lack a `sig/rigor/*.rbs` entry. Tracked here so the RBS sig drift spec can fail
  # loudly when a sig is added but this list is forgotten — the bookkeeping stays honest and the sig backlog stays
  # visible.
  UNSIGNED_NAMESPACES = %w[
    Rigor::Plugin::FactStore::Fact
    Rigor::FlowContribution
    Rigor::FlowContribution::Fact
    Rigor::FlowContribution::MergeResult
    Rigor::FlowContribution::Merger
    Rigor::TypeNode
    Rigor::TypeNode::Identifier
    Rigor::TypeNode::Generic
    Rigor::TypeNode::IntegerLiteral
    Rigor::TypeNode::RangeLiteral
    Rigor::TypeNode::SymbolLiteral
    Rigor::TypeNode::StringLiteral
    Rigor::TypeNode::IndexedAccess
    Rigor::TypeNode::Union
    Rigor::TypeNode::NameScope
    Rigor::TypeNode::ResolverChain
    Rigor::RbsExtended::Reporter
    Rigor::RbsExtended::Reporter::UnresolvedEntry
    Rigor::RbsExtended::Reporter::LossyProjectionEntry
    Rigor::RbsExtended::Reporter::HktDirectiveEntry
    Rigor::Analysis::DependencySourceInference::BoundaryCrossReporter
    Rigor::Analysis::DependencySourceInference::BoundaryCrossReporter::Entry
    Rigor::Environment::Reflection
  ].freeze

  COMBINATOR_SINGLETON = %w[
    bot()
    bound_method_of(req:receiver_type,req:method_name)
    constant_of(req:value)
    data_class_of(keyreq:members,key:class_name)
    data_instance_of(keyreq:members,key:class_name)
    decimal_int_string()
    difference(req:base,req:removed)
    dynamic(req:static_facet)
    finite_float()
    float_range(req:min,req:max,key:exclude_end)
    hash_shape_of(opt:pairs,keyrest:options)
    hex_int_string()
    indexed_access(req:type,req:key)
    int_mask(req:flags)
    int_mask_of(req:type)
    integer_range(req:min,req:max)
    intersection(rest:members)
    key_of(req:type)
    literal_string()
    literal_string_carrier?(req:refined)
    literal_string_compatible?(req:type)
    lowercase_string()
    maybe_of(req:value_type)
    negative_int()
    nominal_of(req:class_name_or_object,key:type_args)
    non_empty_array(opt:element)
    non_empty_hash(opt:key,opt:value)
    non_empty_literal_string()
    non_empty_lowercase_string()
    non_empty_string()
    non_empty_string_compatible?(req:type)
    non_empty_string_difference?(req:diff)
    non_empty_uppercase_string()
    non_lowercase_string()
    non_nan_float()
    non_negative_int()
    non_numeric_string()
    non_positive_int()
    non_uppercase_string()
    non_zero_int()
    non_zero_int_compatible?(req:type)
    non_zero_int_difference?(req:diff)
    numeric_string()
    octal_int_string()
    omit_of(req:type,req:keys)
    partial_of(req:type)
    pick_of(req:type,req:keys)
    positive_int()
    readonly_of(req:type)
    refined(req:base,req:predicate_id)
    required_of(req:type)
    result_of(req:ok_type,req:err_type)
    shape_projection_lossy?(req:type)
    singleton_of(req:class_name_or_object)
    struct_class_of(keyreq:members,key:class_name,key:keyword_init)
    struct_instance_of(keyreq:members,key:class_name)
    top()
    tuple_of(rest:elements)
    union(rest:types)
    universal_int()
    untyped()
    untyped?(req:type)
    uppercase_string()
    value_of(req:type)
    widen_value_pinned(req:type)
  ].freeze

  # `Rigor::Source::Literals` — the literal Symbol/String extraction helpers ADR-2 exposes to plugins so the
  # `is_a?(Prism::SymbolNode)` extraction is written once. A `module_function` module, so its public surface is the
  # singleton method set.
  SOURCE_LITERALS_SINGLETON = %w[
    symbol(req:node)
    symbol_arg(req:call_node,req:index)
    symbol_arguments(req:call_node)
    symbol_name(req:node)
    symbol_named?(req:node,req:name)
    symbol_or_string(req:node)
    symbol_or_string_name(req:node)
  ].freeze
end

RSpec.describe "Public API drift", :public_api_drift do
  def signature(method)
    params = method.parameters.map { |kind, name| "#{kind}:#{name}" }.join(",")
    "#{method.name}(#{params})"
  end

  # When `klass` is `class Foo < Data.define(...)`, the Data-generated readers live on the anonymous parent class rather
  # than on `Foo` itself. Walk through any anonymous (name == nil) parent so the surface snapshot is invariant to
  # whether the carrier was authored as `Foo = Data.define(...) do ... end` or `class Foo < Data.define(...)`.
  def instance_signatures(klass)
    collected = []
    cursor = klass
    while cursor
      collected.concat(cursor.public_instance_methods(false))
      parent = cursor.superclass
      break unless parent && parent.name.nil? && parent != Object

      cursor = parent
    end
    collected.uniq.sort.map { |name| signature(klass.instance_method(name)) }
  end

  def singleton_signatures(klass)
    klass.singleton_methods(false).sort.map { |name| signature(klass.method(name)) }
  end

  describe "the plugin-facing interfaces (ADR-128)" do
    it "declares the expected member set for each interface" do
      declared = PluginBoundary.interface_members.transform_values { |members| members.to_a.sort }

      expect(declared).to eq(PublicApiDriftSnapshots::PLUGIN_INTERFACE_MEMBERS)
    end
  end

  describe "Rigor::Scope" do
    it "exposes the expected instance method surface (an internal change detector, not a promise)" do
      expect(instance_signatures(Rigor::Scope)).to eq(PublicApiDriftSnapshots::SCOPE_INSTANCE)
    end

    it "exposes the expected class method surface" do
      expect(singleton_signatures(Rigor::Scope)).to eq(PublicApiDriftSnapshots::SCOPE_SINGLETON)
    end
  end

  describe "Rigor::Environment" do
    it "exposes the expected instance method surface" do
      expect(instance_signatures(Rigor::Environment)).to eq(PublicApiDriftSnapshots::ENVIRONMENT_INSTANCE)
    end

    it "exposes the expected class method surface" do
      expect(singleton_signatures(Rigor::Environment)).to eq(PublicApiDriftSnapshots::ENVIRONMENT_SINGLETON)
    end
  end

  describe "Rigor::Type::Combinator" do
    it "exposes the expected factory surface" do
      expect(singleton_signatures(Rigor::Type::Combinator)).to eq(PublicApiDriftSnapshots::COMBINATOR_SINGLETON)
    end
  end

  describe "Rigor::Reflection" do
    it "exposes the expected read-side facade surface" do
      expect(singleton_signatures(Rigor::Reflection)).to eq(PublicApiDriftSnapshots::REFLECTION_SINGLETON)
    end
  end

  describe "Rigor::Reflection::ClassDeclaration" do
    it "exposes the expected value-object surface" do
      expect(instance_signatures(Rigor::Reflection::ClassDeclaration))
        .to eq(PublicApiDriftSnapshots::CLASS_DECLARATION_INSTANCE)
      expect(singleton_signatures(Rigor::Reflection::ClassDeclaration))
        .to eq(PublicApiDriftSnapshots::CLASS_DECLARATION_SINGLETON)
    end
  end

  describe "Rigor::Reflection::DeclaredCall" do
    it "exposes the expected value-object surface" do
      expect(instance_signatures(Rigor::Reflection::DeclaredCall))
        .to eq(PublicApiDriftSnapshots::DECLARED_CALL_INSTANCE)
      expect(singleton_signatures(Rigor::Reflection::DeclaredCall))
        .to eq(PublicApiDriftSnapshots::DECLARED_CALL_SINGLETON)
    end
  end

  describe "Rigor::Trinary" do
    it "exposes the expected value-object surface" do
      expect(instance_signatures(Rigor::Trinary)).to eq(PublicApiDriftSnapshots::TRINARY_INSTANCE)
      expect(singleton_signatures(Rigor::Trinary)).to eq(PublicApiDriftSnapshots::TRINARY_SINGLETON)
    end
  end

  describe "Rigor::Plugin::OptimisticReturn" do
    it "exposes the expected value-object surface" do
      expect(instance_signatures(Rigor::Plugin::OptimisticReturn))
        .to eq(PublicApiDriftSnapshots::OPTIMISTIC_RETURN_INSTANCE)
      expect(singleton_signatures(Rigor::Plugin::OptimisticReturn))
        .to eq(PublicApiDriftSnapshots::OPTIMISTIC_RETURN_SINGLETON)
    end
  end

  describe "Rigor::Source::Literals" do
    it "exposes the expected literal-extraction surface" do
      expect(singleton_signatures(Rigor::Source::Literals)).to eq(PublicApiDriftSnapshots::SOURCE_LITERALS_SINGLETON)
    end
  end

  describe "Rigor::Plugin" do
    it "exposes the expected registration surface" do
      expect(singleton_signatures(Rigor::Plugin)).to eq(PublicApiDriftSnapshots::PLUGIN_SINGLETON)
    end
  end

  describe "Rigor::Plugin::Base" do
    it "exposes the expected instance surface" do
      expect(instance_signatures(Rigor::Plugin::Base)).to eq(PublicApiDriftSnapshots::PLUGIN_BASE_INSTANCE)
    end

    it "exposes the expected class surface" do
      expect(singleton_signatures(Rigor::Plugin::Base)).to eq(PublicApiDriftSnapshots::PLUGIN_BASE_SINGLETON)
    end
  end

  describe "Rigor::Plugin::Manifest" do
    it "exposes the expected value-object surface" do
      expect(instance_signatures(Rigor::Plugin::Manifest)).to eq(PublicApiDriftSnapshots::PLUGIN_MANIFEST_INSTANCE)
    end
  end

  describe "Rigor::Plugin::Services" do
    it "exposes the expected DI accessor surface" do
      expect(instance_signatures(Rigor::Plugin::Services)).to eq(PublicApiDriftSnapshots::PLUGIN_SERVICES_INSTANCE)
    end
  end

  describe "Rigor::Plugin::Registry" do
    it "exposes the expected read-side surface" do
      expect(instance_signatures(Rigor::Plugin::Registry)).to eq(PublicApiDriftSnapshots::PLUGIN_REGISTRY_INSTANCE)
    end
  end

  describe "Rigor::Plugin::Blueprint" do
    it "exposes the expected materialise surface (ADR-15 Phase 3)" do
      expect(instance_signatures(Rigor::Plugin::Blueprint)).to eq(PublicApiDriftSnapshots::PLUGIN_BLUEPRINT_INSTANCE)
    end
  end

  describe "Rigor::Plugin::TrustPolicy" do
    it "exposes the expected policy surface" do
      expect(instance_signatures(Rigor::Plugin::TrustPolicy)).to eq(
        PublicApiDriftSnapshots::PLUGIN_TRUST_POLICY_INSTANCE
      )
    end
  end

  describe "Rigor::Plugin::IoBoundary" do
    it "exposes the expected I/O surface" do
      expect(instance_signatures(Rigor::Plugin::IoBoundary)).to eq(
        PublicApiDriftSnapshots::PLUGIN_IO_BOUNDARY_INSTANCE
      )
    end
  end

  describe "Rigor::FlowContribution" do
    it "exposes the expected bundle surface" do
      expect(instance_signatures(Rigor::FlowContribution)).to eq(
        PublicApiDriftSnapshots::FLOW_CONTRIBUTION_INSTANCE
      )
    end
  end

  describe "Rigor::FlowContribution::MergeResult" do
    it "exposes the expected merge-result surface" do
      expect(instance_signatures(Rigor::FlowContribution::MergeResult)).to eq(
        PublicApiDriftSnapshots::FLOW_CONTRIBUTION_MERGE_RESULT_INSTANCE
      )
    end
  end

  describe "Rigor::FlowContribution::Merger" do
    it "exposes the expected merger entry-point surface" do
      expect(singleton_signatures(Rigor::FlowContribution::Merger)).to eq(
        PublicApiDriftSnapshots::FLOW_CONTRIBUTION_MERGER_SINGLETON
      )
    end
  end

  describe "Rigor::FlowContribution::Fact" do
    it "exposes the expected canonical-fact surface" do
      expect(instance_signatures(Rigor::FlowContribution::Fact)).to eq(
        PublicApiDriftSnapshots::FLOW_CONTRIBUTION_FACT_INSTANCE
      )
    end
  end

  describe "Rigor::Plugin::FactStore" do
    it "exposes the expected publish / read / iterate surface" do
      expect(instance_signatures(Rigor::Plugin::FactStore)).to eq(
        PublicApiDriftSnapshots::PLUGIN_FACT_STORE_INSTANCE
      )
    end
  end

  describe "Rigor::Plugin::FactStore::Fact" do
    it "exposes the expected (plugin_id, name, value) data shape" do
      expect(instance_signatures(Rigor::Plugin::FactStore::Fact)).to eq(
        PublicApiDriftSnapshots::PLUGIN_FACT_STORE_FACT_INSTANCE
      )
    end
  end

  describe "Rigor::Plugin::Manifest::Consumption" do
    it "exposes the expected (plugin_id, name, optional) data shape" do
      expect(instance_signatures(Rigor::Plugin::Manifest::Consumption)).to eq(
        PublicApiDriftSnapshots::PLUGIN_MANIFEST_CONSUMPTION_INSTANCE
      )
    end
  end

  describe "Rigor::TypeNode::Identifier" do
    it "exposes the expected ADR-13 slice-1 named-type carrier surface" do
      expect(instance_signatures(Rigor::TypeNode::Identifier)).to eq(
        PublicApiDriftSnapshots::TYPE_NODE_IDENTIFIER_INSTANCE
      )
    end
  end

  describe "Rigor::TypeNode::Generic" do
    it "exposes the expected ADR-13 slice-1 generic-type carrier surface" do
      expect(instance_signatures(Rigor::TypeNode::Generic)).to eq(
        PublicApiDriftSnapshots::TYPE_NODE_GENERIC_INSTANCE
      )
    end
  end

  describe "Rigor::TypeNode::IntegerLiteral" do
    it "exposes the expected ADR-13 slice-3 integer-literal AST surface" do
      expect(instance_signatures(Rigor::TypeNode::IntegerLiteral)).to eq(
        PublicApiDriftSnapshots::TYPE_NODE_INTEGER_LITERAL_INSTANCE
      )
    end
  end

  describe "Rigor::TypeNode::RangeLiteral" do
    it "exposes the expected ADR-109 range-literal AST surface" do
      expect(instance_signatures(Rigor::TypeNode::RangeLiteral)).to eq(
        PublicApiDriftSnapshots::TYPE_NODE_RANGE_LITERAL_INSTANCE
      )
    end
  end

  describe "Rigor::TypeNode::SymbolLiteral" do
    it "exposes the expected ADR-13 follow-up symbol-literal AST surface" do
      expect(instance_signatures(Rigor::TypeNode::SymbolLiteral)).to eq(
        PublicApiDriftSnapshots::TYPE_NODE_SYMBOL_LITERAL_INSTANCE
      )
    end
  end

  describe "Rigor::TypeNode::StringLiteral" do
    it "exposes the expected ADR-13 follow-up string-literal AST surface" do
      expect(instance_signatures(Rigor::TypeNode::StringLiteral)).to eq(
        PublicApiDriftSnapshots::TYPE_NODE_STRING_LITERAL_INSTANCE
      )
    end
  end

  describe "Rigor::TypeNode::IndexedAccess" do
    it "exposes the expected ADR-13 slice-3 indexed-access AST surface" do
      expect(instance_signatures(Rigor::TypeNode::IndexedAccess)).to eq(
        PublicApiDriftSnapshots::TYPE_NODE_INDEXED_ACCESS_INSTANCE
      )
    end
  end

  describe "Rigor::TypeNode::Union" do
    it "exposes the expected ADR-13 follow-up union AST surface" do
      expect(instance_signatures(Rigor::TypeNode::Union)).to eq(
        PublicApiDriftSnapshots::TYPE_NODE_UNION_INSTANCE
      )
    end
  end

  describe "Rigor::TypeNode::NameScope" do
    it "exposes the expected ADR-13 slice-3 resolver-context surface" do
      expect(instance_signatures(Rigor::TypeNode::NameScope)).to eq(
        PublicApiDriftSnapshots::TYPE_NODE_NAME_SCOPE_INSTANCE
      )
    end
  end

  describe "Rigor::TypeNode::ResolverChain" do
    it "exposes the expected ADR-13 slice-3 chain surface" do
      expect(instance_signatures(Rigor::TypeNode::ResolverChain)).to eq(
        PublicApiDriftSnapshots::TYPE_NODE_RESOLVER_CHAIN_INSTANCE
      )
    end
  end

  describe "Rigor::Plugin::TypeNodeResolver" do
    it "exposes the expected ADR-13 slice-2 resolver base surface" do
      expect(instance_signatures(Rigor::Plugin::TypeNodeResolver)).to eq(
        PublicApiDriftSnapshots::PLUGIN_TYPE_NODE_RESOLVER_INSTANCE
      )
    end
  end

  describe "Rigor::Plugin::Macro::BlockAsMethod" do
    it "exposes the expected ADR-16 slice-1a value-class surface" do
      expect(instance_signatures(Rigor::Plugin::Macro::BlockAsMethod)).to eq(
        PublicApiDriftSnapshots::PLUGIN_MACRO_BLOCK_AS_METHOD_INSTANCE
      )
    end
  end

  describe "Rigor::Plugin::Macro::HeredocTemplate" do
    it "exposes the expected ADR-16 slice-2a value-class surface" do
      expect(instance_signatures(Rigor::Plugin::Macro::HeredocTemplate)).to eq(
        PublicApiDriftSnapshots::PLUGIN_MACRO_HEREDOC_TEMPLATE_INSTANCE
      )
    end
  end

  describe "Rigor::Plugin::Macro::HeredocTemplate::Emit" do
    it "exposes the expected ADR-16 slice-2a emit-row surface" do
      expect(instance_signatures(Rigor::Plugin::Macro::HeredocTemplate::Emit)).to eq(
        PublicApiDriftSnapshots::PLUGIN_MACRO_HEREDOC_TEMPLATE_EMIT_INSTANCE
      )
    end
  end

  describe "Rigor::Plugin::Macro::HeredocTemplate::ReturnsFromArg" do
    it "exposes the expected ADR-18 per-call-site return-type surface" do
      expect(instance_signatures(Rigor::Plugin::Macro::HeredocTemplate::ReturnsFromArg)).to eq(
        PublicApiDriftSnapshots::PLUGIN_MACRO_HEREDOC_TEMPLATE_RETURNS_FROM_ARG_INSTANCE
      )
    end
  end

  describe "Rigor::Plugin::Macro::TraitRegistry" do
    it "exposes the expected ADR-16 slice-3a value-class surface" do
      expect(instance_signatures(Rigor::Plugin::Macro::TraitRegistry)).to eq(
        PublicApiDriftSnapshots::PLUGIN_MACRO_TRAIT_REGISTRY_INSTANCE
      )
    end
  end

  describe "Rigor::Plugin::Macro::NestedClassTemplate" do
    it "exposes the expected ADR-36 slice-A value-class surface" do
      expect(instance_signatures(Rigor::Plugin::Macro::NestedClassTemplate)).to eq(
        PublicApiDriftSnapshots::PLUGIN_MACRO_NESTED_CLASS_TEMPLATE_INSTANCE
      )
    end
  end

  describe "Rigor::Plugin::TemplateUnit" do
    it "exposes the expected #392 template-unit value-class surface" do
      expect(instance_signatures(Rigor::Plugin::TemplateUnit)).to eq(
        PublicApiDriftSnapshots::PLUGIN_TEMPLATE_UNIT_INSTANCE
      )
    end
  end

  # RBS sig drift detection. The runtime drift snapshots above catch accidental changes to the public Ruby API; this
  # block catches the dual: when a public Ruby method is added to a drift-pinned namespace but the matching
  # `sig/rigor/*.rbs` entry is forgotten. The v0.0.9 cache regression hid for months because every runtime addition
  # since v0.0.9 had drifted away from the RBS sigs without any check; landing this spec ensures the same gap cannot
  # reopen silently.
  #
  # Skips namespaces that have no RBS sig at all (yet) — those are deliberate gaps tracked in the broader sig-coverage
  # backlog (lib/rigor/plugin/, lib/rigor/flow_contribution/, lib/rigor/cache/, lib/rigor/analysis/, …).
  describe "RBS sig drift" do
    def sig_env
      @sig_env ||= begin
        require "rbs"
        loader = RBS::EnvironmentLoader.new
        loader.add(path: Pathname("sig"))
        RBS::Environment.from_loader(loader).resolve_type_names
      end
    end

    def sig_method_kinds_for(class_name)
      rbs_name = RBS::TypeName.parse("::#{class_name}")
      entry = sig_env.class_decls[rbs_name] || sig_env.class_alias_decls[rbs_name]
      return nil if entry.nil?

      instance = []
      singleton = []
      entry.each_decl do |decl|
        decl.members.each { |member| collect_method_member(member, instance, singleton) }
      end
      { instance: instance, singleton: singleton }
    end

    def collect_method_member(member, instance, singleton)
      case member
      when RBS::AST::Members::MethodDefinition
        case member.kind
        when :instance then instance << member.name.to_s
        when :singleton then singleton << member.name.to_s
        when :singleton_instance
          instance << member.name.to_s
          singleton << member.name.to_s
        end
      when RBS::AST::Members::AttrReader, RBS::AST::Members::AttrWriter, RBS::AST::Members::AttrAccessor
        # `attr_reader name: T` declares an instance reader (and writer for AttrAccessor / AttrWriter).
        instance << member.name.to_s
        if member.is_a?(RBS::AST::Members::AttrAccessor) || member.is_a?(RBS::AST::Members::AttrWriter)
          instance << "#{member.name}="
        end
      when RBS::AST::Members::Alias
        # `alias eql? ==` declares an alias. Both target and new name resolve at runtime to the same method.
        bucket = member.kind == :singleton ? singleton : instance
        bucket << member.new_name.to_s
      end
    end

    def names_from_snapshot(snapshot)
      snapshot.map { |s| s.split("(").first }
    end

    def expect_sig_covers(class_name:, kind:, snapshot:)
      sig_methods = sig_method_kinds_for(class_name)
      expect(sig_methods).not_to(
        be_nil,
        "expected sig/rigor/*.rbs to declare #{class_name.inspect}, but no decl was found"
      )
      runtime = names_from_snapshot(snapshot)
      missing = runtime - sig_methods.fetch(kind)
      expect(missing).to(
        be_empty,
        "RBS sig for #{class_name} missing #{kind} methods: #{missing.inspect}"
      )
    end

    it "covers Rigor::Scope instance methods" do
      expect_sig_covers(class_name: "Rigor::Scope", kind: :instance,
                        snapshot: PublicApiDriftSnapshots::SCOPE_INSTANCE)
    end

    it "covers Rigor::Scope singleton methods" do
      expect_sig_covers(class_name: "Rigor::Scope", kind: :singleton,
                        snapshot: PublicApiDriftSnapshots::SCOPE_SINGLETON)
    end

    it "covers Rigor::Environment instance methods" do
      expect_sig_covers(class_name: "Rigor::Environment", kind: :instance,
                        snapshot: PublicApiDriftSnapshots::ENVIRONMENT_INSTANCE)
    end

    it "covers Rigor::Environment singleton methods" do
      expect_sig_covers(class_name: "Rigor::Environment", kind: :singleton,
                        snapshot: PublicApiDriftSnapshots::ENVIRONMENT_SINGLETON)
    end

    it "covers Rigor::Type::Combinator singleton methods" do
      expect_sig_covers(class_name: "Rigor::Type::Combinator", kind: :singleton,
                        snapshot: PublicApiDriftSnapshots::COMBINATOR_SINGLETON)
    end

    it "covers Rigor::Reflection singleton methods" do
      expect_sig_covers(class_name: "Rigor::Reflection", kind: :singleton,
                        snapshot: PublicApiDriftSnapshots::REFLECTION_SINGLETON)
    end

    it "covers Rigor::Reflection::ClassDeclaration members" do
      expect_sig_covers(class_name: "Rigor::Reflection::ClassDeclaration", kind: :instance,
                        snapshot: PublicApiDriftSnapshots::CLASS_DECLARATION_INSTANCE)
    end

    it "covers Rigor::Reflection::DeclaredCall members" do
      expect_sig_covers(class_name: "Rigor::Reflection::DeclaredCall", kind: :instance,
                        snapshot: PublicApiDriftSnapshots::DECLARED_CALL_INSTANCE)
    end

    it "covers Rigor::Trinary methods" do
      expect_sig_covers(class_name: "Rigor::Trinary", kind: :instance,
                        snapshot: PublicApiDriftSnapshots::TRINARY_INSTANCE)
      expect_sig_covers(class_name: "Rigor::Trinary", kind: :singleton,
                        snapshot: PublicApiDriftSnapshots::TRINARY_SINGLETON)
    end

    it "covers Rigor::Source::Literals singleton methods" do
      expect_sig_covers(class_name: "Rigor::Source::Literals", kind: :singleton,
                        snapshot: PublicApiDriftSnapshots::SOURCE_LITERALS_SINGLETON)
    end

    # Namespaces without an RBS sig today — recorded so the absence is visible in test output, not silent. Adding a sig
    # file removes the corresponding entry from this list.
    it "lists drift-pinned namespaces that still lack an RBS sig" do
      unsigned = PublicApiDriftSnapshots::UNSIGNED_NAMESPACES
      missing_sig = unsigned.reject { |name| sig_method_kinds_for(name) }
      # Allow the list to be either fully missing (current state) or fully signed (someone added all sigs at once). A
      # partial state means a sig was added but the list wasn't updated — fail so the bookkeeping stays honest.
      next if missing_sig.empty?

      expect(missing_sig).to eq(unsigned)
    end
  end
end
