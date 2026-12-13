# frozen_string_literal: true

require "prism"
require_relative "../../reflective_spelling_matrix"

# Spelling-matrix columns for the censuses, mutation floors and callee floors.
module ReflectiveSpellingMatrix
  # What the census columns share: a call as text, a re-parse that finds a cell's call in a tree a typed entry point
  # indexes, and the type a local holds after a typed program.
  module CensusColumns
    module_function

    # `[receiver text or nil, name, [argument text, ...]]` of a call node.
    def call_text(call) = [call.receiver&.slice, call.name.to_s, call.arguments&.arguments&.map(&:slice) || []]

    # `source` parsed again, and the node in that tree at `node`'s span.
    def reparse(source, node)
      root = Prism.parse(source).value
      [root, ReflectiveSpellingMatrix.node_at(root, node.location.start_offset, node.location.length)]
    end

    # The type `local` holds at the program's last top-level statement ({Rigor::Inference::ScopeIndexer.index}).
    def local_at_end(source, local)
      root = Prism.parse(source).value
      scope = Rigor::Inference::ScopeIndexer.index(root, default_scope: Rigor::Scope.empty)[root.statements.body.last]
      scope.local(local)&.describe
    end

    # A Set of names, or the `:all` a scan answers when every name counts, as JSON-able text.
    def names_text(names) = names.is_a?(Set) ? names.map(&:to_s).sort : names.to_s

    def environment = (@environment ||= Rigor::Environment.default)
  end

  # The call a literal `send` makes, as the evaluator reads it (`literal_send_target(node) || node`).
  column "rigor/inference/alias_mutation_floor.rb#SEND_NAMES",
         target: :push, args: "x", program: "x = 1\n%<prelude>s%<call>s\n" do |_source, node|
    CensusColumns.call_text(Rigor::Inference::AliasMutationFloor.literal_send_target(node) || node)
  end

  # Whether the alias floor's site collector reads the call's plain arguments as kept by another holder.
  column "rigor/inference/alias_mutation_floor/site_collector.rb#KEEPING_CALLS",
         target: :push, args: "x", program: "x = []\n%<prelude>s%<call>s\n" do |_source, node|
    Rigor::Inference::AliasMutationFloor::SiteCollector.new.keeps_arguments?(node)
  end

  # The parameters of `f` its callee write census reads as written: the receiver of an opaque dispatch (`OPAQUE`), the
  # arguments of a `send` whose name is no literal (`SENDS`), and a mutator the content scans do not count (`merge!`).
  column "rigor/inference/callee_write_census.rb#OPAQUE",
         target: :merge!, args: "x", program: "def f(o, x)\n%<prelude>s%<call>s\nend\n" do |source, _node|
    def_node = Prism.parse(source).value.statements.body.first
    tables = Rigor::Inference::StatementEvaluator.const_get(:CENSUS_TABLES)
    Rigor::Inference::CalleeWriteCensus.scan(def_node.body, { o: :same, x: :same }, tables: tables, rebinds: {})
                                       .written.map(&:to_s).sort
  end

  # Whether a call with a literal block in a `class_eval` body is a `define_method` that runs on an instance again.
  column "rigor/inference/census_foreign_block.rb#SEND_CALLS",
         target: :define_method, args: ":m", program: "class K\n%<prelude>s%<call>s { @a = 1 }\nend\n" do |_, node|
    Rigor::Inference::CensusForeignBlock.define_method_call?(node)
  end

  # Whether the call reaches the frame's locals by name, which escapes every local of the body.
  column "rigor/inference/construction_escape.rb#SEND_CALLS",
         target: :eval, args: "\"1\"", program: "%<prelude>s%<call>s\n" do |_source, node|
    Rigor::Inference::ConstructionEscape.frame_call_name?(node)
  end

  # Whether the call names `===` as a definer, direct or through a sender (the per-file rescue census).
  column "rigor/inference/error_info.rb#SEND_CALLS",
         target: :define_method, args: ":===", program: "%<prelude>s%<call>s { true }\n" do |_source, node|
    Rigor::Inference::ErrorInfo.defines_case_equality?(node)
  end

  # The file's global write census, less its global writers: `define_method(:write)` defines `write`, a computed
  # name any method.
  column "rigor/inference/global_write_census.rb#SEND_CALLS",
         target: :define_method, args: ":write", program: "%<prelude>s%<call>s\n" do |source, _node|
    Rigor::Inference::GlobalWriteCensus.scan(Prism.parse(source).value)
                                       .reject { |entry| entry.first == :global_writer }
                                       .map { |entry| entry.map(&:to_s) }.sort
  end

  # Whether running the call may reach `reset!`, the project method that writes `$g`.
  column "rigor/inference/global_writer_reach.rb#SEND_CALLS",
         target: :reset!,
         program: "def reset! = ($g = 1)\nclass K; end\no = Object.new\n%<prelude>s%<call>s\n" do |source, node|
    root, call = CensusColumns.reparse(source, node)
    scope = Rigor::Inference::ScopeIndexer.index(root, default_scope: Rigor::Scope.empty)[call]
    Rigor::Inference::GlobalWriterReach.may_write?(call, :$g, scope)
  end

  # Whether a guard's narrowing ends at the call: `String#strip` on the String `o` keeps it, a code-running name and
  # a method nothing resolves do not.
  column "rigor/inference/guard_rebinding.rb#CODE_RUNNING_NAMES",
         target: :strip, program: "o = +\"\"\n%<prelude>s%<call>s\n" do |_source, node|
    scope = Rigor::Scope.empty(environment: CensusColumns.environment)
                        .with_local(:o, Rigor::Type::Combinator.nominal_of("String"))
    Rigor::Inference::GuardRebinding.call_runs_foreign_code?(node, scope)
  end

  # The ivar writer entries the cross-file census ({Rigor::Inference::ScopeIndexer::ConstantTables}, which passes the
  # owning class) records for the call inside an instance method of `K`. `SINGLETON_CLASS_CALLS` is read in the same
  # visit, on a `singleton_class` receiver no row spells.
  column "rigor/inference/ivar_writer_census.rb#SEND_CALLS",
         target: :instance_variable_set, args: ":@a, 1",
         program: "class K\n  def m\n    o = Object.new\n%<prelude>s%<call>s\n  end\nend\n" do |source, _node|
    census = Rigor::Inference::ScopeIndexer::ConstantTables.constant_write_census(Prism.parse(source).value)
    Rigor::Inference::GlobalWriteCensus.ivar_set_entries(census.write_census.census)
                                       .map { |entry| entry.map(&:to_s) }.sort
  end

  # The call a literal-named `Method` object makes, as the evaluator reads it (`method_object_target(node) || node`),
  # and the variables the opaque-mutation floor reads as handed to code that may mutate them.
  column "rigor/inference/opaque_mutation.rb#SEND_NAMES",
         target: :clear, program: "o = [1]\n%<prelude>s%<call>s\n" do |_source, node|
    made = Rigor::Inference::OpaqueMutation.method_object_target(node) || node
    reads = Rigor::Inference::OpaqueMutation.reached_reads(node, []).map { |read| read.name.to_s }.sort
    { "made" => CensusColumns.call_text(made), "reads" => reads }
  end

  # The writer call an explicit receiver makes, seen through a literal `send`: `[name, [argument text]]`.
  column "rigor/inference/receiver_writer_call.rb#SEND_CALLS",
         target: :attr_writer, args: ":w", program: "class K; end\no = K\n%<prelude>s%<call>s\n" do |_source, node|
    name, arguments = Rigor::Inference::ReceiverWriterCall.called(node)
    [name&.to_s, arguments.map(&:slice)]
  end

  # The parameters `f`'s own recursion rebinds (`"all"` when a call by a name the scan cannot read may recurse).
  column "rigor/inference/recursion_rebinding.rb#REFLECTIVE_CALLS",
         target: :f, args: "n - 1, m", program: "def f(n, m)\n%<prelude>s%<call>s\nend\n" do |source, _node|
    def_node = Prism.parse(source).value.statements.body.first
    CensusColumns.names_text(Rigor::Inference::RecursionRebinding.rebound_parameters(def_node))
  end

  # The locals another holder may write, so a remover on them is not narrowed (`"all"` for a frame call).
  column "rigor/inference/remover_holder_scan.rb#REFLECTIVE_CALLS",
         target: :tap, program: "o = []\n%<prelude>s%<call>s\n" do |source, _node|
    CensusColumns.names_text(Rigor::Inference::RemoverHolderScan.unsafe_names(Prism.parse(source).value.statements))
  end

  # The index `||=` sites the generic block-return pass marks: a store through `o`, an alias of `cache`, may fill the
  # slot `cache[e] ||= e` reads, and so may a store through any method name.
  column "rigor/inference/repeated_or_writes.rb#DYNAMIC_SEND",
         target: :[]=, args: "e, 1",
         program: "cache = {}\nxs.map do |e|\no = cache\n%<prelude>s%<call>s\ncache[e] ||= e\nend\n" do |source, _|
    block = ReflectiveSpellingMatrix.first_call(source, :map).block
    scope = Rigor::Scope.empty.with_local(:cache, Rigor::Type::Combinator.untyped)
    Rigor::Inference::RepeatedOrWrites.sites(block, {}, scope).at(nil).map(&:slice)
  end

  # The type of `a` after it is handed to `poke`, which writes its parameter: a literal `send` resolves to the callee
  # (`send_hand_off?`), and one whose name is no literal is an opaque sink (`opaque_sink_call?`).
  column "rigor/inference/statement_evaluator.rb#SEND_HAND_OFFS",
         target: :poke, args: "a",
         program: "class K; end\no = Object.new\ndef poke(h) = h << 2\na = [1]\n%<prelude>s%<call>s\na\n" do |source, _|
    CensusColumns.local_at_end(source, :a)
  end

  # The type of `v` after `a(v)`, whose local `o = Helper.new` is handed `arr` by `o.c(arr)`: a dispatching call on
  # `o` leaves it untyped in the callee, so `c` resolves by name and `Other#c`, which writes, floors `v`.
  column "rigor/inference/statement_evaluator.rb#DISPATCHING_CALLS",
         target: :singleton_class,
         program: "class Helper\n  def c(x) = x.size\nend\nclass Other\n  def c(x) = x << 2\nend\nclass K; end\n" \
                  "def a(arr)\n  o = Helper.new\n%<prelude>s%<call>s\n  o.c(arr)\nend\nv = [1]\na(v)\nv\n" do |src, _|
    CensusColumns.local_at_end(src, :v)
  end
end
