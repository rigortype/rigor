# frozen_string_literal: true

require "prism"
require "rigor/inference/scope_indexer"
require "rigor/inference/scope_indexer/surface_writes"
require_relative "../../reflective_spelling_matrix"

# Spelling-matrix columns for the typer, the frame globals, refinements and the discovery walk.
module ReflectiveSpellingMatrix
  # The programs the columns below share, and how they read one: the scope `ScopeIndexer.index` gives a node, the
  # discovery tables of the root scope as plain Strings, and the call's site as the typer builds it.
  module DiscoveryReading
    # The locals a row may name. None of them names a method a site below reads (`name` is `:other`), so only the
    # call itself can move an answer.
    LOCALS = <<~RUBY
      o = Object.new
      items = [o]
      name = :other
      names = [:other]
      prefix = "p"
    RUBY

    # A class whose `lit` types differently on its instances and on the class object, called from an instance method.
    TYPED = <<~RUBY
      module Mod
        def lit(x) = :mod
      end
      class K
        def self.lit(x) = :singleton
        def lit(x) = :instance
        %<prelude>s
        def run
          o = K.new
          items = [o]
          name = :lit
          names = [:lit, 1]
          prefix = "l"
          %<call>s
        end
      end
    RUBY

    # A refinement of `K` in effect at a top-level call.
    REFINED = <<~RUBY
      module Mod; end
      class K; end
      module Loud
        refine(K) do
          def lit(x) = :refined
        end
      end
      using Loud
      %<prelude>s
      o = K.new
      items = [o]
      name = :lit
      names = [:lit, 1]
      prefix = "l"
      %<call>s
    RUBY

    # The call at the top level.
    TOP = "%<prelude>s#{LOCALS}%<call>s\n".freeze

    # The call as a statement of a class body; `M` and `CM` are modules to mix in.
    CLASS_BODY = "module M; end\nmodule CM; end\nclass K\n%<prelude>s#{LOCALS}%<call>s\nend\n".freeze

    # The call as a statement of a module body.
    MODULE_BODY = "module K\n%<prelude>s#{LOCALS}%<call>s\nend\n".freeze

    # The call in a module's `self.included(o)` hook, whose parameter is the `o` receiver.
    INCLUDED_HOOK = <<~RUBY
      module CM; end
      module K
        %<prelude>s
        def self.included(o)
          items = []
          name = :other
          names = []
          prefix = "p"
          %<call>s
        end
      end
    RUBY

    module_function

    def indexed(source)
      program = Prism.parse(source).value
      [program, Rigor::Inference::ScopeIndexer.index(program, default_scope: Rigor::Scope.empty)]
    end

    def root_scope(source)
      program, index = indexed(source)
      index[program]
    end

    # The scope the index gives the node at `node`'s offset in a fresh parse of `source`, and that node.
    def scope_and_node(source, node)
      program, index = indexed(source)
      found = ReflectiveSpellingMatrix.node_at(program, node.location.start_offset, node.location.length)
      [index[found], found]
    end

    # The nodes of `root` the block accepts, in pre-order.
    def nodes(root, &accept)
      found = []
      walk = lambda do |node|
        found << node if accept.call(node)
        node.compact_child_nodes.each(&walk)
      end
      walk.call(root)
      found
    end

    def stringify(value)
      case value
      when Hash then value.to_h { |key, entry| [stringify(key), stringify(entry)] }.sort.to_h
      when Array, Set then value.map { |entry| stringify(entry) }
      when nil, true, false then value
      else value.to_s
      end
    end

    # The call's own site, as `ExpressionTyper#call_result_type_for` builds it, without a block type.
    def site(node, typer)
      receiver = node.receiver ? typer.type_of(node.receiver) : typer.scope.self_type
      args = (node.arguments&.arguments || []).map { |argument| typer.type_of(argument) }
      Rigor::Inference::MethodDispatcher::CallContext.build(
        receiver: receiver, method_name: node.name, args: args, block_type: nil,
        environment: typer.scope.environment, call_node: node, scope: typer.scope
      )
    end

    # `LastLine::SelfEvidence#context` as a String: `"main"`, the declaration's name, or nil.
    def reader_context(evidence, reader)
      context = evidence.context(reader)
      context.is_a?(Prism::Node) ? context.constant_path.slice : context&.to_s
    end

    def gets_readers(root) = nodes(root) { it.is_a?(Prism::CallNode) && it.name == :gets && it.receiver.nil? }

    # The envelope keys of `K` whose kind is one of `kinds`.
    def envelope_keys(source, *kinds)
      envelopes = root_scope(source).discovered_parameter_envelopes.fetch("K", {})
      stringify(envelopes.keys.select { |key| key.is_a?(Array) && kinds.include?(key.first) }).sort
    end
  end

  # The typer's `literal_send` rung, read as the type of the whole call (a direct call answers through other rungs).
  column "rigor/inference/call_ladder/literal_send.rb#LITERAL_SEND_SELECTORS",
         target: :lit, args: "1", program: DiscoveryReading::TYPED do |source, node|
    scope, call = DiscoveryReading.scope_and_node(source, node)
    Rigor::Inference::ExpressionTyper.new(scope: scope).type_of(call).describe
  end

  column "rigor/inference/call_ladder/refined.rb#REFINED_NAMING_CALLS",
         target: :lit, args: "1", program: DiscoveryReading::REFINED do |source, node|
    scope, call = DiscoveryReading.scope_and_node(source, node)
    typer = Rigor::Inference::ExpressionTyper.new(scope: scope)
    Rigor::Inference::CallLadder::Refined.try_call(DiscoveryReading.site(call, typer), typer)&.describe
  end

  # Whether the call may set `$_` in its frame.
  column "rigor/inference/last_line.rb#SENDS", target: :gets, program: DiscoveryReading::TOP do |_source, node|
    Rigor::Inference::LastLine.call_may_set?(node)
  end

  # The `self` of the two `gets` readers after a mixin in `K`'s body (`K`'s `def self.r`, then the top-level one), and
  # whether `K` is dirty. `taints_file?` reads the `send` family and the method objects (`METHOD_OBJECTS`).
  column "rigor/inference/last_line/self_evidence.rb#SENDS",
         target: :include, args: "M",
         program: "module M; end\nclass K\n%<prelude>s#{DiscoveryReading::LOCALS}%<call>s\ndef self.r = gets\nend\n" \
                  "gets\n" do |source, _node|
    root = Prism.parse(source).value
    evidence = Rigor::Inference::LastLine::SelfEvidence.new(root)
    readers = DiscoveryReading.gets_readers(root)
    [*readers.map { |reader| DiscoveryReading.reader_context(evidence, reader) }, evidence.dirty?("K")]
  end

  # The `self` of the call itself when it is a reader, then of a `gets` after it: a literal name a naming call takes
  # does not taint the name.
  column "rigor/inference/last_line/self_evidence.rb#NAMING_CALLS",
         target: :gets, program: "#{DiscoveryReading::TOP}gets\n" do |source, node|
    root = Prism.parse(source).value
    evidence = Rigor::Inference::LastLine::SelfEvidence.new(root)
    call = ReflectiveSpellingMatrix.node_at(root, node.location.start_offset, node.location.length)
    [call, DiscoveryReading.gets_readers(root).last].map do |reader|
      reader.is_a?(Prism::CallNode) ? DiscoveryReading.reader_context(evidence, reader) : nil
    end
  end

  # Whether the call is known to rebind `$~` in its frame.
  column "rigor/inference/match_rebinding/calls.rb#SENDS",
         target: :sub, args: '/a/, "b"', program: DiscoveryReading::TOP do |_source, node|
    Rigor::Inference::MatchRebinding::Calls.rebinds?(node, Rigor::Scope.empty)
  end

  # Whether the call is one past the name table that may rebind its frame, and whether it may be `binding`.
  column "rigor/inference/match_rebinding/self_calls.rb#SENDS",
         target: :start_with?, args: "/a/", program: DiscoveryReading::TOP do |_source, node|
    self_calls = Rigor::Inference::MatchRebinding::SelfCalls
    [self_calls.named_match?(node), self_calls.sends_binding?(node)]
  end

  # The deferred-range rows of `K` after the call, without their offsets: `module_function(:m)` adds a singleton row
  # for `m` beside the `def`'s instance row. The receiverless call is the prescan's own; the other spellings are
  # `Spellings.arguments`'.
  column "rigor/inference/module_function_state/spellings.rb#SEND_CALLS",
         target: :module_function, args: ":m",
         program: "module K\n%<prelude>sdef m = 1\n#{DiscoveryReading::LOCALS}%<call>s\nend\n" do |source, _node|
    ranges = DiscoveryReading.root_scope(source).discovered_deferred_ranges.values.flatten(1)
    DiscoveryReading.stringify(ranges.map { |(_from, _to, *row)| row }).sort
  end

  # The refinement table after the call with a `def` block. `string_literal_call?` reads the `send` family and the
  # naming calls (`NAMING_CALLS`), `literal_target` the `send` family.
  column "rigor/inference/refine_census.rb#SEND_CALLS",
         target: :refine, args: "String",
         program: "module K; end\nmodule Loud\n%<prelude>s#{DiscoveryReading::LOCALS}%<call>s do\ndef lit = 1\nend\n" \
                  "end\n" do |source, _node|
    DiscoveryReading.stringify(DiscoveryReading.root_scope(source).discovered_refinements)
  end

  # The names of the ownerless, kindless deferred-range rows a definer's literal name records.
  column "rigor/inference/scope_indexer.rb#DEFINER_SEND_CALLS",
         target: :define_method, args: ":dm", program: DiscoveryReading::CLASS_BODY do |source, _node|
    ranges = DiscoveryReading.root_scope(source).discovered_deferred_ranges.values.flatten(1)
    ranges.filter_map { |(_from, _to, name, kind, owner)| name.to_s if name && kind.nil? && owner.nil? }.sort
  end

  # The hook-extend envelope keys of `K` its `self.included(o)` hook records.
  column "rigor/inference/scope_indexer.rb#HOOK_SEND_CALLS",
         target: :extend, args: "CM", program: DiscoveryReading::INCLUDED_HOOK do |source, _node|
    DiscoveryReading.envelope_keys(source, :hook_extend, :hook_extend_open)
  end

  # The includes table after the call in a class body.
  column "rigor/inference/scope_indexer.rb#SEND_CALL_NAMES",
         target: :include, args: "M", program: DiscoveryReading::CLASS_BODY do |source, _node|
    DiscoveryReading.stringify(DiscoveryReading.root_scope(source).discovered_includes)
  end

  # `K`'s methods, and the envelope marks of `K`, after an `attr_reader` in its body.
  column "rigor/inference/scope_indexer.rb#SURFACE_SEND_CALLS",
         target: :attr_reader, args: ":x", program: DiscoveryReading::CLASS_BODY do |source, _node|
    scope = DiscoveryReading.root_scope(source)
    marks = scope.discovered_parameter_envelopes.fetch("K", {}).keys.grep_v(Array)
    [DiscoveryReading.stringify(scope.discovered_methods.fetch("K", {})), DiscoveryReading.stringify(marks).sort]
  end

  # `K`'s method visibilities after the call in its body.
  column "rigor/inference/scope_indexer.rb#VISIBILITY_SEND_CALLS",
         target: :private, args: ":m",
         program: "class K\n%<prelude>sdef m = 1\n#{DiscoveryReading::LOCALS}%<call>s\nend\n" do |source, _node|
    DiscoveryReading.stringify(DiscoveryReading.root_scope(source).discovered_method_visibilities.fetch("K", {}))
  end

  # `K`'s method visibilities after a top-level call: only a constant receiver reaches the site.
  column "rigor/inference/scope_indexer.rb#constant_public_class_method_names",
         target: :public_class_method, args: ":m",
         program: "class K\ndef self.m = 1\nprivate_class_method :m\nend\n#{DiscoveryReading::TOP}" do |source, _node|
    DiscoveryReading.stringify(DiscoveryReading.root_scope(source).discovered_method_visibilities.fetch("K", {}))
  end

  # The census type of `@x`, which a method sets to nil, then to 1 past a block that returns: the `nil` stays unless
  # the block is a frame of its own.
  column "rigor/inference/scope_indexer/class_ivar_index.rb#SEND_CALLS",
         target: :define_method, args: ":m",
         program: "class K\n%<prelude>sdef m0\n#{DiscoveryReading::LOCALS}@x = nil\n%<call>s { return 3 }\n@x = 1\n" \
                  "end\nend\n" do |source, _node|
    table = Rigor::Inference::ScopeIndexer::ClassIvarIndex.build_class_ivar_index(Prism.parse(source).value,
                                                                                  Rigor::Scope.empty)
    table.fetch("K", {})[:@x]&.describe
  end

  # The includes table after a top-level call.
  column "rigor/inference/scope_indexer/mixin_tables.rb#toplevel_include_owner",
         target: :include, args: "M",
         program: "module M; end\nclass K; end\n#{DiscoveryReading::TOP}" do |source, _node|
    DiscoveryReading.stringify(DiscoveryReading.root_scope(source).discovered_includes)
  end

  # Whether `K`'s `self.included(o)` hook may define a singleton method on its includer.
  column "rigor/inference/singleton_hook_definers.rb#OPAQUE_CALLS",
         target: :extend, args: "CM", program: DiscoveryReading::INCLUDED_HOOK do |source, _node|
    root = Prism.parse(source).value
    hook = DiscoveryReading.nodes(root) { it.is_a?(Prism::DefNode) && it.name == :included }.first
    Rigor::Inference::SingletonHookDefiners.may_define_singleton?(hook)
  end

  # The surface-write rows (ADR-137, #3774 S1) a visibility call in a method body files, as
  # `verb side kind target payload` without the site.
  column "rigor/inference/scope_indexer/surface_writes/verbs.rb#VISIBILITY_SETTERS",
         target: :private, args: ":greet",
         program: "class K\n%<prelude>sdef greet = 1\ndef run(o, name, names, prefix, items)\n%<call>s\nend\nend\n" \
         do |source, _node|
    Rigor::Inference::ScopeIndexer::SurfaceWrites.rows(Prism.parse(source).value, "matrix.rb").map do |row|
      row.drop(2).inspect
    end
  end

  # The modules an `extend` on a module's own `self` names, or nil.
  column "rigor/inference/synthetic_method_scanner.rb#CONCERN_SEND_CALLS",
         target: :extend, args: "ActiveSupport::Concern", program: DiscoveryReading::MODULE_BODY do |_source, node|
    Rigor::Inference::SyntheticMethodScanner.concern_extend_arguments(node)&.map(&:slice)
  end
end
