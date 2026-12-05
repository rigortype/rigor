# frozen_string_literal: true

# The fixtures of `spec/integration/definition_witness_spec.rb` (ADR-119, amendment 2026-12-02): the seeds of the
# list rules and the red team's attacks on them (`docs/notes/20261202-v050-design-definition.md`, Appendix B). The
# red team's fixtures are carried over shape for shape under the design record's names (`h1`…`h8`, `g1`, `r3a`…,
# `D1`…, `ty2`, `mp`, `es`, and its fixtures A–G), reduced to the classes each question needs.
#
# Each fixture is a small project. `files` is what Rigor reads and Ruby runs, in order; `prelude` is Ruby the
# child loads first and Rigor never sees (a gem, or an `ActiveSupport::Concern` stand-in). The question is the
# method `name` on `klass`'s `side`, and `truth` is the Ruby expression whose value is the owner Ruby finds
# (`:none` where it finds no method). A fixture whose source reads `ENV["Q"]` is run in both worlds.
#
# `expect` says what the owner-level witness holds the candidate set to:
#
# - `:contains` — the candidate owners contain Ruby's owner in every world;
# - `:refuses` — the set declines (`incomplete`, or an external entry that is `:unknown`);
# - `:unowned` — Ruby's definer is a `def` discovery files under no owner, which only the site reader can name:
#   `Reflection.method_definers` reports `unowned_def?` and is not `closed?`;
# - `:residual` — a named limit: the set answers, and Ruby's owner is not among its candidates. Each fixture
#   states `closed`: where it is true a reader that edits is wrong too, where it is false only a reader that lists
#   is. The classes are named in `docs/internal-spec/inference-engine.md`; adding a fixture to this class is a
#   reviewed change.
#
# `known`, `closed` and `tainted` are asserted where a fixture states them.
module DefinitionWitnessFixtures # rubocop:disable Metrics/ModuleLength
  Fixture = Data.define(:id, :files, :prelude, :klass, :name, :side, :truth, :expect, :known, :closed, :tainted,
                        :note)

  CONCERN_PRELUDE = <<~RUBY
    module ActiveSupport
      module Concern
        def self.extended(base) = base.instance_variable_set(:@_blocks, [])
        def included(base = nil, &block)
          return @_blocks << block if base.nil?

          @_blocks.each { |body| base.class_eval(&body) }
          base.extend(const_get(:ClassMethods)) if const_defined?(:ClassMethods)
        end
      end
    end
  RUBY

  GEM_LOUD = "module GemLoud; def greet = :gem; end\n"
  GEM_MOD = "module GemMod; def greet = :gem; end\n"
  CONCERN_AND_MACRO = "#{CONCERN_PRELUDE}class Module; def rescue_with(*) = nil; end\n".freeze
  OPENING = "#{CONCERN_PRELUDE}class Module; def helper_module = Module.new; end\n".freeze
  GEM_HELPERS = "module Helpers; def greet = :gem; end\n"
  CONCERN_AND_HELPERS = "#{CONCERN_PRELUDE}#{GEM_HELPERS}".freeze
  DELEGATE = "class Module; def delegate(name, to:) = define_method(name) { send(to).send(name) }; end\n"
  CORE_EXT = "module Enumerable; def index_by = :core_ext; end\n"
  BODY_OF_BASE = "C.instance_method(:greet).source_location == Base.instance_method(:greet).source_location ? Base : C"
  NO_SINGLETON = "(C.method(:greet).owner rescue :none)"
  NO_METHOD = "(C.instance_method(:greet).owner rescue :none)"
  THROUGH_RUNNER = "Runner.new.run(C.new).method(:greet).owner"
  CHAIN_OF_102 = "#{(0..101).map { |i| "class K#{i}#{" < K#{i - 1}" if i.positive?}; end" }.join("\n")}\n".freeze

  INCLUDING_CHAIN = (1..101).map { |i| "module M#{i}; include M#{i - 1}; end" }.join("\n")
  MODULES_OF_102 = "module M0; def greet = :deep; end\n#{INCLUDING_CHAIN}\n".freeze
  DEFAULTS = { files: nil, prelude: nil, klass: "C", name: :greet, side: :instance, truth: nil, expect: :contains,
               known: nil, closed: nil, tainted: nil, note: nil }.freeze

  def self.fixture(id, source, **stated)
    options = DEFAULTS.merge(stated)
    owner_of = options[:side] == :singleton ? "method" : "instance_method"
    options[:truth] ||= "#{options[:klass]}.#{owner_of}(:#{options[:name]}).owner"
    options[:files] ||= { "a.rb" => source }
    Fixture.new(id: id, **options)
  end

  SEEDS = [
    fixture("own_def", "class C; def greet = :c; end\n", known: true, closed: true, tainted: []),
    fixture("override", "class Base; def greet = :base; end\nclass C < Base; def greet = :c; end\n",
            known: true, closed: true),
    fixture("inherited", "class Base; def greet = :base; end\nclass C < Base; end\n", known: true, closed: true),
    fixture("included", "module M; def greet = :m; end\nclass C; include M; end\n", known: true, closed: true),
    fixture("prepended", "module P; def greet = :p; end\nclass C; prepend P; def greet = :c; end\n", known: true),
    fixture("nested_mixin", "module B; def greet = :b; end\nmodule A; include B; end\nclass C; include A; end\n",
            known: true),
    fixture("conditional_mixin", <<~RUBY, known: false, closed: false),
      module Q; def greet = :q; end
      class Base; def greet = :base; end
      class C < Base; include Q if ENV["Q"]; end
    RUBY
    fixture("possible_def", <<~RUBY, known: false, closed: false),
      class Base; def greet = :base; end
      class C < Base
        def greet = :c if ENV["Q"]
      end
    RUBY
    fixture("attr_reader", "class C; attr_reader :greet; end\n", known: true, closed: true),
    fixture("literal_define_method", "class C; define_method(:greet) { :c }; end\n", known: true),
    fixture("alias", "class C; def hello = :c; alias greet hello; end\n", known: true),
    fixture("def_then_attr", "class C; def greet = :c; attr_reader :greet; end\n", note: "D1"),
    fixture("def_then_alias", "class C; def hello = :h; def greet = :c; alias_method :greet, :hello; end\n",
            note: "D2"),
    fixture("def_then_define_method", "class C; def greet = :c; define_method(:greet) { :d }; end\n", note: "D7"),
    fixture("conditional_defs", <<~RUBY, note: "d6b"),
      class C
        if ENV["Q"]
          def greet = :one
        else
          def greet = :two
        end
      end
    RUBY
    fixture("two_files", nil, known: true,
                              files: { "a.rb" => "class C; def greet = :first; end\n",
                                       "b.rb" => "class C; def greet = :second; end\n" },
                              note: "the Paperclip shape: one key defined in two files; never pair the def tables"),
    fixture("module_function_extender", nil, klass: "Thumb", name: :shell_quote, side: :singleton, known: true,
                                             files: { "a.rb" => "module Shell\n  module_function\n  " \
                                                                "def shell_quote(text) = text\nend\n",
                                                      "b.rb" => "class Thumb\n  extend Shell\nend\n" },
                                             note: "E16: the extender is never the owner"),
    fixture("module_function_own", "module Shell\n  module_function\n  def shell_quote(text) = text\nend\n",
            klass: "Shell", name: :shell_quote, side: :singleton, known: true),
    fixture("extend_self", "module ES\n  extend self\n  def helper = :instance\n  def self.helper = :singleton\nend\n",
            klass: "ES", name: :helper, side: :singleton, note: "es"),
    fixture("external_declares", <<~RUBY, name: :between?, known: false),
      class Base; def between?(low, high) = false; end
      class C < Base; include Comparable; end
    RUBY
    fixture("external_lacks", <<~RUBY, known: true),
      class Base; def greet = :base; end
      class C < Base; include Comparable; end
    RUBY
    fixture("external_unknown", <<~RUBY, expect: :refuses, known: false, prelude: GEM_LOUD, note: "fx3"),
      class Base; def greet = :base; end
      class C < Base; include GemLoud; end
    RUBY
    fixture("project_declared_concern", <<~RUBY, known: false, prelude: CONCERN_AND_MACRO, note: "R3"),
      module Handling
        extend ActiveSupport::Concern
        included { rescue_with :handler }
      end
      class Base; def greet = :base; end
      class C < Base; include Handling; end
    RUBY
    # Ruby files the visibility change as a method entry on C (`owner` answers C); its body is still Base's `def`.
    fixture("bare_private", "class Base; def greet = :base; end\nclass C < Base; private :greet; end\n",
            known: true, closed: true, truth: BODY_OF_BASE, note: "a recorded visibility is not a definer"),
    fixture("toplevel_def_of_the_name", "def greet = :top\nclass C; def greet = :c; end\n", known: true, closed: true),
    fixture("unsettled_fork", <<~RUBY, known: false, closed: false),
      module M; def greet = :m; end
      class Base; include M; def greet = :base; end
      class C < Base; include M; end
    RUBY
    fixture("open_order_external",
            <<~RUBY, expect: :refuses, prelude: GEM_LOUD, note: "an order mark covers a prepend"),
              module Q; def greet = :q; end
              class C; def greet = :c; include GemLoud; include Q if ENV["Q"]; end
            RUBY
    fixture("open_order_external_declares", <<~RUBY, name: :between?, known: false),
      module Q; def between?(low, high) = :q; end
      class C; def between?(low, high) = :c; include Comparable; include Q if ENV["Q"]; end
    RUBY
    fixture("stray_copy", <<~RUBY, side: :singleton, expect: :refuses, known: false, note: "#1607"),
      module M; def greet(x) = x; end
      class Base; extend M; def self.greet = 1; end
      class C < Base; extend M; end
    RUBY
    fixture("stray_copy_behind_the_read", <<~RUBY, side: :singleton, expect: :refuses, known: false),
      module M; def greet(x = 0) = x; end
      module Q; def greet = :q; end
      class Base; extend M; end
      class Mid < Base; extend M; end
      class C < Mid
        def self.greet = 1
        extend Q if ENV["Q"]
      end
    RUBY
    fixture("singleton_hook_behind_the_read", <<~RUBY, side: :singleton, expect: :refuses, known: false),
      module M
        def self.included(base) = base.extend(ClassMethods)
        module ClassMethods; def other = 1; end
      end
      module Q; def greet = :q; end
      class C
        include M
        def self.greet = :c
        extend Q if ENV["Q"]
      end
    RUBY
    fixture("truncated_chain", "#{CHAIN_OF_102}class K0; def greet = :root; end\nclass K101; def near = 1; end\n",
            klass: "K101", expect: :refuses, known: false)
  ].freeze

  RED_TEAM = [
    fixture("h1", nil, expect: :unowned, closed: false,
                       files: { "a.rb" => "module Concern1; def self.included(base) = Helper1.patch(base); end\n" \
                                          "class C; def greet = :c; end\n",
                                "b.rb" => "module Helper1\n  def self.patch(base) = " \
                                          "base.class_eval { def greet = :helper }\n" \
                                          "end\nclass C; include Concern1; end\n" }),
    fixture("h2",
            <<~RUBY, expect: :unowned, closed: false, tainted: %i[set_unknown_mark hook_on_chain dynamic_surface]),
              module E2; def self.extended(base) = base.class_eval { def greet = :hook }; end
              class C; def greet = :c; extend E2; end
            RUBY
    fixture("h3", <<~RUBY, expect: :unowned, closed: false, prelude: CONCERN_PRELUDE),
      module Blk
        extend ActiveSupport::Concern
        included do
          def greet = :block
        end
      end
      class C; def greet = :c; include Blk; end
    RUBY
    fixture("h4", <<~RUBY, expect: :unowned, closed: false),
      module Hook4; def self.included(base) = base.prepend(Module.new { def greet = :anonymous }); end
      class C; def greet = :c; include Hook4; end
    RUBY
    fixture("h4_named", <<~RUBY, closed: false, tainted: %i[set_unknown_mark hook_on_chain]),
      BUILT = Module.new { def greet = :built }
      module Hook4; def self.included(base) = base.prepend(BUILT); end
      class C; def greet = :c; include Hook4; end
    RUBY
    fixture("h5", <<~RUBY, known: false, closed: false, tainted: [:hook_on_chain]),
      module Installer
        module Overrides; def greet = :over; end
        def self.install(base) = base.prepend(Overrides)
      end
      module Concern5; def self.included(base) = Installer.install(base); end
      class C; def greet = :c; include Concern5; end
    RUBY
    fixture("hook_with_chain_module", <<~RUBY, known: false, closed: false, tainted: [:hook_on_chain]),
      module Installer
        module Overrides; def greet = :over; end
        def self.install(base) = base.prepend(Overrides)
      end
      module Concern5; def self.included(base) = Installer.install(base); end
      module Behind; def greet = :behind; end
      class Unrelated; def greet = :unrelated; end
      class C; def greet = :c; include Behind; include Concern5; end
    RUBY
    fixture("hook_on_declared_external",
            <<~RUBY, known: false, tainted: %i[hook_on_chain dynamic_surface], prelude: OPENING),
              module Opening
                extend ActiveSupport::Concern
                included { extend(helper_module) }
              end
              class Base; def greet = :base; end
              class C < Base; include Opening; end
            RUBY
    fixture("h6", <<~RUBY, closed: false, tainted: %i[hook_on_chain object_extension]),
      module Over6; def greet = :over; end
      module Concern6; define_singleton_method(:included) { |base| base.prepend(Over6) }; end
      class C; def greet = :c; include Concern6; end
    RUBY
    fixture("h7", <<~RUBY, closed: false),
      module Tracker
        def inherited(sub)
          super
          sub.prepend(Loud7)
        end
      end
      module Loud7; def greet = :loud; end
      class Base; extend Tracker; end
      class C < Base; def greet = :c; end
    RUBY
    fixture("h7b", <<~RUBY, closed: false, tainted: %i[set_unknown_mark hook_on_chain]),
      module P7; def greet = :p; end
      class Base; def self.inherited(sub) = sub.prepend(P7); end
      class C < Base; def greet = :c; end
    RUBY
    fixture("h7b_class_eval", <<~RUBY, closed: false),
      module P7; def greet = :p; end
      class Base; def self.inherited(sub) = sub.class_eval { prepend P7 }; end
      class C < Base; def greet = :c; end
    RUBY
    fixture("singleton_prepend_splat", <<~RUBY, side: :singleton, tainted: [:set_unknown_mark], note: "s1"),
      module SP; def greet = :sp; end
      MODS = [SP].freeze
      class C
        def self.greet = :c
        singleton_class.prepend(*MODS)
      end
    RUBY
    fixture("g1_project", <<~RUBY, known: false, closed: false, tainted: %i[set_unknown_mark dynamic_surface]),
      module Loud; def greet = :loud; end
      MODS = [Loud].freeze
      class Base; def greet = :base; end
      class C < Base; include(*MODS); end
    RUBY
    fixture("g1", <<~RUBY, expect: :residual, known: false, closed: false, prelude: GEM_LOUD),
      MODS = [GemLoud].freeze
      class Base; def greet = :base; end
      class C < Base; include(*MODS); end
    RUBY
    fixture("r3a", <<~RUBY, known: false, prelude: GEM_MOD, note: "the site reader's body test refuses it, A7"),
      module GemMod; VERSION = 1; end
      class Base; def greet = :base; end
      class C < Base; include GemMod; end
    RUBY
    fixture("r3b", <<~RUBY, expect: :residual, prelude: GEM_MOD),
      module GemMod; def extra = 1; end
      class Base; def greet = :base; end
      class C < Base; include GemMod; end
    RUBY
    fixture("r3c", <<~RUBY, known: false, prelude: DELEGATE),
      module Delegating; delegate :greet, to: :itself_proxy; end
      class Base; def greet = :base; end
      class C < Base; include Delegating; end
    RUBY
    fixture("r3e", <<~RUBY, known: false),
      module Computed; %w[greet].each { |name| define_method(name) { :computed } }; end
      class Base; def greet = :base; end
      class C < Base; include Computed; end
    RUBY
    fixture("D8", <<~RUBY, known: true, closed: false, tainted: [:removal]),
      class Base; def greet = :base; end
      class C < Base
        def greet = :c
        remove_method :greet
      end
    RUBY
    fixture("D8_undef", <<~RUBY, closed: false, tainted: [:removal], truth: NO_METHOD),
      class Base; def greet = :base; end
      class C < Base; undef greet; end
    RUBY
    fixture("ty2_extend", <<~RUBY, known: true, closed: false, tainted: [:object_extension], truth: THROUGH_RUNNER),
      module Loud; def greet = :loud; end
      class C; def greet = :c; end
      class Runner; def run(x) = x.extend(Loud); end
    RUBY
    fixture("ty2_singleton_def", <<~RUBY, expect: :unowned, closed: false, truth: THROUGH_RUNNER),
      class C; def greet = :c; end
      class Runner
        def run(y)
          def y.greet = :own
          y
        end
      end
    RUBY
    fixture("h8", <<~RUBY, closed: false, prelude: CONCERN_PRELUDE),
      module ConcB; def greet = :b; end
      module ConcA
        extend ActiveSupport::Concern
        included do
          include ConcB
        end
        def greet = :a
      end
      class C; include ConcA; end
    RUBY
    fixture("A_hook_prepend", <<~RUBY, closed: false),
      module Loud
        def self.included(base) = base.prepend(Overrides)
        module Overrides; def greet = :loud; end
      end
      class C; include Loud; def greet = :c; end
    RUBY
    fixture("B_hook_class_eval_prepend", <<~RUBY, closed: false),
      module Conc
        def self.included(base) = base.class_eval { prepend Wrap }
        module Wrap; def greet = :wrapped; end
      end
      class C; include Conc; def greet = :c; end
    RUBY
    fixture("C_splat_prepend", <<~RUBY, closed: false),
      module Shout; def greet = :shout; end
      class C
        MODS = [Shout].freeze
        prepend(*MODS)
        def greet = :c
      end
    RUBY
    fixture("D_hook_defines", <<~RUBY, expect: :unowned, closed: false),
      module Stamps; def self.included(base) = base.class_eval { def greet = :stamped }; end
      class C; def greet = :c; include Stamps; end
    RUBY
    fixture("E_nonconst_include", <<~RUBY),
      module Polite; def greet = :polite; end
      class C
        HELPER = Polite
        include HELPER
        def greet = :c
      end
    RUBY
    fixture("E2_nonconst_include_alone", <<~RUBY),
      module Polite; def greet = :polite; end
      class C
        HELPER = Polite
        include HELPER
      end
    RUBY
    fixture("F_hook_include", <<~RUBY, closed: false),
      module Routes
        def self.included(base) = base.include(Extra)
        module Extra; def greet = :extra; end
      end
      class C; include Routes; def greet = :c; end
    RUBY
    fixture("G_hook_include_behind", <<~RUBY, closed: false),
      module Routes
        def self.included(base) = base.include(Extra)
        module Extra; def greet = :extra; end
      end
      class Base; def greet = :base; end
      class C < Base; include Routes; end
    RUBY
    fixture("sf_hook_extend", <<~RUBY, name: :build, side: :singleton, expect: :refuses, note: "Q3"),
      module ConcSH
        def self.included(base) = base.extend(ClassMethods)
        module ClassMethods; def build = :cm; end
      end
      class Base; def self.build = :base; end
      class C < Base; include ConcSH; end
    RUBY
    fixture("r3d", <<~RUBY, prelude: "require 'forwardable'\n"),
      module Greeting
        extend Forwardable
        def_delegators :greeter, :greet
      end
      class Base; def greet = :base; end
      class C < Base; include Greeting; end
    RUBY
    fixture("r3f", <<~RUBY, known: false),
      module Greeting; module_eval "def greet = :evaled", __FILE__, __LINE__; end
      class Base; def greet = :base; end
      class C < Base; include Greeting; end
    RUBY
    fixture("r3g", <<~RUBY, klass: "Admin::Foo", expect: :refuses, prelude: GEM_HELPERS),
      class Base; def greet = :base; end
      module Admin; module Helpers; end; end
      class Admin::Foo < Base; include Helpers; end
    RUBY
    fixture("r3h", <<~RUBY, klass: "Admin::Foo"),
      module Helpers; def greet = :top; end
      module Admin; module Helpers; def greet = :admin; end; end
      class Admin::Foo; include Helpers; end
    RUBY
    fixture("r3i",
            <<~RUBY, klass: "Admin::KZ", expect: :refuses, prelude: CONCERN_AND_HELPERS),
              module Admin; module Helpers; end; end
              module Admin::Conc
                extend ActiveSupport::Concern
                included do
                  include Helpers
                end
              end
              class Base; def greet = :base; end
              module Admin; class KZ < Base; include Admin::Conc; end; end
            RUBY
    fixture("D3_alias_then_def", "class C; def hello = :h; alias_method :greet, :hello; def greet = :c; end\n"),
    fixture("D9", "class C\n  def greet = :c\n  private\n  attr_writer :greet\n  alias greet greet\nend\n"),
    fixture("real_conditional_singleton_defs", <<~RUBY, klass: "Sync", name: :barrier, side: :singleton),
      module Sync
        case
        when ENV["Q"]
          def self.barrier = :one
        else
          def self.barrier = :two
        end
      end
    RUBY
    fixture("mp", <<~RUBY, expect: :residual, name: :index_by, prelude: CORE_EXT)
      class Base; def index_by = :base; end
      class C < Base; include Enumerable; end
    RUBY
  ].freeze

  RUNNER = "class Runner; def run(x) = x.extend(L); end\n"
  L_AND_C = "module L; def greet = :l; end\nclass C; def greet = :c; end\n"
  W_AND_C = "module W; def greet = :w; end\nclass C; def greet = :c; end\n"
  BASE = "class Base; def greet = :base; end\n"
  RUN = "Holder.new.run(C.new).method(:greet).owner"
  DYNAMIC = { expect: :residual, known: true, closed: false, tainted: [:dynamic_surface] }.freeze
  UNSEEN = { expect: :residual, known: true, closed: true }.freeze
  SEEN = { expect: :residual, known: true, closed: false }.freeze
  # #3567 — a mixin call outside a method body on a receiver that is no constant and no lexical `self` marks its
  # module object-extended, so the set lists the module beside its hits and is not closed.
  MARKED = { expect: :contains, known: true, closed: false }.freeze
  # #3581 — an `include` or `prepend` there of a module the project declares also marks it class-mixed, so every
  # chain carries the `:class_mixed` mark, which a name the module defines does not discharge: `known` is false.
  MIXED = MARKED.merge(known: false).freeze
  OV = "module Ov; def greet = :ov; end\n"

  # Review round 1 on #3595: what the object-extended mark reaches.
  EXTENDED_REACH = [
    fixture("extended_module_includes", "module L0; def greet = :l0; end\nmodule L; include L0; end\n" \
                                        "class C; def greet = :c; end\n#{RUNNER}",
            truth: THROUGH_RUNNER, known: true, closed: false, tainted: [:object_extension]),
    fixture("extended_module_prepends", "module L0; def greet = :l0; end\nmodule L; prepend L0; end\n" \
                                        "class C; def greet = :c; end\n#{RUNNER}",
            truth: THROUGH_RUNNER, known: true, closed: false, tainted: [:object_extension]),
    fixture("extended_module_chain_cut", "#{MODULES_OF_102}class C; def greet = :c; end\n" \
                                         "class Runner; def run(x) = x.extend(M101); end\n",
            truth: THROUGH_RUNNER, expect: :residual, known: true, closed: false, tainted: [:object_extension]),
    fixture("extended_module_includes_external",
            "module L; include GemLoud; end\nclass C; def greet = :c; end\n#{RUNNER}",
            truth: THROUGH_RUNNER, prelude: GEM_LOUD, expect: :residual, known: true, closed: false,
            tainted: [:object_extension])
  ].freeze

  # A removal or a definition the class body spells without a literal name leaves the dynamic mark (or an
  # open-names mark) on the class and no row for the name: the set is tainted, and still lists the tables' owner.
  DYNAMIC_SURFACE = [
    fixture("removal_by_send", "#{BASE}class C < Base\n  def greet = :c\n  send(:remove_method, :greet)\nend\n",
            **DYNAMIC),
    fixture("removal_on_the_constant", "#{BASE}class C < Base\n  def greet = :c\nend\nC.remove_method(:greet)\n",
            **DYNAMIC),
    fixture("removal_by_send_on_the_constant",
            "#{BASE}class C < Base\n  def greet = :c\nend\nC.send(:remove_method, :greet)\n", **DYNAMIC),
    fixture("removal_of_a_constant_name",
            "#{BASE}class C < Base\n  N = :greet\n  def greet = :c\n  remove_method N\nend\n", **DYNAMIC),
    fixture("removal_in_an_iterator",
            "#{BASE}class C < Base\n  def greet = :c\n  %i[greet].each { |n| remove_method n }\nend\n", **DYNAMIC),
    fixture("removal_in_another_class", "#{BASE}class C < Base\n  def greet = :c\nend\n" \
                                        "class Tool\n  def self.strip = C.remove_method(:greet)\nend\nTool.strip\n",
            **DYNAMIC),
    fixture("define_method_in_an_iterator",
            "#{BASE}class C < Base\n  %i[greet].each { |n| define_method(n) { :c } }\nend\n", **DYNAMIC),
    fixture("define_method_in_a_class_macro",
            "#{BASE}class C < Base\n  def self.mk(n) = define_method(n) { :c }\n  mk :greet\nend\n", **DYNAMIC),
    fixture("attr_reader_splat", "#{BASE}class C < Base\n  attr_reader(*%i[greet])\nend\n", **DYNAMIC),
    fixture("computed_alias_method",
            "#{BASE}class C < Base\n  def hello = :h\n  [:greet].each { |n| alias_method n, :hello }\nend\n",
            **DYNAMIC),
    fixture("def_delegators_splat", "#{BASE}class C < Base\n  extend Forwardable\n  NAMES = %i[greet].freeze\n  " \
                                    "def_delegators :@inner, *NAMES\nend\n",
            prelude: "require 'forwardable'\n", expect: :residual, closed: false, tainted: [:dynamic_surface]),
    fixture("singleton_define_method_in_an_iterator",
            "class Base; def self.greet = :base; end\nclass C < Base\n  class << self\n    " \
            "%i[greet].each { |n| define_method(n) { :c } }\n  end\nend\n",
            side: :singleton, expect: :residual, closed: false, tainted: [:dynamic_surface]),
    fixture("singleton_attr_reader_splat",
            "class Base; def self.greet = :base; end\nclass C < Base\n  class << self\n    " \
            "attr_reader(*%i[greet])\n  end\nend\n",
            side: :singleton, expect: :residual, closed: false, tainted: [:dynamic_surface]),
    fixture("dynamic_surface_behind_the_hit",
            "class Base; def base = 1; class_eval \"def other = 1\"; end\nclass C < Base; def greet = :c; end\n",
            known: true, closed: false, tainted: [:dynamic_surface]),
    fixture("dynamic_surface_behind_a_possible_hit",
            "class Base; def base = 1; class_eval \"def other = 1\"; end\n" \
            "class C < Base\n  def greet = :c if ENV[\"Q\"]\nend\n",
            truth: NO_METHOD, known: false, tainted: [:dynamic_surface]),
    fixture("string_class_eval", "#{BASE}class C < Base\n  class_eval \"def greet = :c\"\nend\n", **DYNAMIC)
  ].freeze

  # Shapes no table records: the set is `Known`, untainted and closed, and Ruby's owner is outside it.
  UNSEEN_BY_THE_TABLES = [
    fixture("extend_at_top_level", "#{L_AND_C}X = C.new\nX.extend(L)\n", truth: "X.method(:greet).owner", **SEEN,
                                                                         tainted: %i[object_extension dynamic_surface]),
    fixture("extend_in_a_class_body", "#{L_AND_C}class Holder\n  X = C.new\n  X.extend(L)\nend\n",
            truth: "Holder::X.method(:greet).owner", **SEEN),
    fixture("extend_in_a_block", "#{L_AND_C}X = C.new\n[X].each { |x| x.extend(L) }\n",
            truth: "X.method(:greet).owner", **MARKED),
    fixture("extend_in_a_lambda", "#{L_AND_C}EXT = ->(x) { x.extend(L) }\n",
            truth: "EXT.call(C.new).method(:greet).owner", **MARKED),
    fixture("extend_in_define_method", "#{L_AND_C}class Holder\n  define_method(:run) { |x| x.extend(L) }\nend\n",
            truth: RUN, **MARKED),
    fixture("extend_by_send", "#{L_AND_C}class Holder\n  def run(x) = x.send(:extend, L)\nend\n", truth: RUN, **UNSEEN),
    fixture("extend_with_a_variable", "#{L_AND_C}class Holder\n  def run(x, m = L) = x.extend(m)\nend\n",
            truth: RUN, **UNSEEN),
    fixture("singleton_class_include",
            "#{L_AND_C}class Holder\n  def run(x) = x.tap { it.singleton_class.include(L) }\nend\n",
            truth: RUN, expect: :residual, known: false, closed: false),
    fixture("singleton_def_at_top_level",
            "class C; def greet = :c; end\nX = C.new\nclass << X\n  def greet = :own\nend\n",
            truth: "X.method(:greet).owner", **SEEN, tainted: [:object_extension]),
    fixture("prepend_in_an_iterator", "#{W_AND_C}[C].each { |k| k.class_eval { prepend W } }\n", **UNSEEN),
    fixture("prepend_in_a_lambda", "#{W_AND_C}Boot = ->(k) { k.prepend(W) }\nBoot.call(C)\n", **MIXED),
    fixture("prepend_through_const_get", "#{W_AND_C}Object.const_get(:C).prepend(W)\n", **MIXED),
    fixture("delegate_in_a_class_body",
            "#{BASE}class C < Base\n  delegate :greet, to: :inner\n  def inner = Base.new\nend\n",
            prelude: DELEGATE, **SEEN),
    fixture("lexical_shadow", "module M; def greet = :m; end\n#{BASE}module NS\n  module M; end\n  " \
                              "class C < Base; include M; end\nend\n", klass: "NS::C", **UNSEEN)
  ].freeze

  # Shapes that pin one line of the candidate set each (review round 1, M3).
  PINS = [
    fixture("singleton_attr_reader", "class C; class << self; attr_reader :greet; end; end\n", side: :singleton,
                                                                                               known: true),
    fixture("settled_fork_behind_a_possible_def", <<~RUBY, known: false),
      module M; def other = 1; end
      class Top; def greet = :top; end
      class Base < Top; include M; def greet = :base; end
      class C < Base
        include M
        def greet = :c if ENV["Q"]
      end
    RUBY
    fixture("open_order_superclass_external", <<~RUBY, known: false, prelude: "class GemBase; end\n"),
      module Q; def greet = :q; end
      class C < GemBase
        def greet = :c
        include Q if ENV["Q"]
      end
    RUBY
    fixture("possible_singleton_def_under_a_hook", <<~RUBY, side: :singleton, expect: :refuses, truth: NO_SINGLETON),
      module Conc
        def self.included(base) = base.extend(ClassMethods)
        module ClassMethods; def other = 1; end
      end
      class Base; include Conc; end
      class C < Base
        def self.greet = :c if ENV["Q"]
      end
    RUBY
    fixture("hook_by_singleton_alias", <<~RUBY, known: false, closed: false, tainted: [:hook_on_chain]),
      module O; def greet = :o; end
      module H
        def self.setup(base) = base.prepend(O)
        class << self; alias included setup; end
      end
      class C; def greet = :c; include H; end
    RUBY
    fixture("off_chain_attr_reader", <<~RUBY, known: false, closed: false),
      module Installer
        module Overrides; attr_reader :greet; end
        def self.install(base) = base.prepend(Overrides)
      end
      module Concern5; def self.included(base) = Installer.install(base); end
      class C; def greet = :c; include Concern5; end
    RUBY
    fixture("module_singleton_under_its_own_hook", <<~RUBY, klass: "M", side: :singleton, closed: false),
      module M
        def self.included(base) = nil
        def greet = :instance
        def self.greet = :singleton
      end
    RUBY
    fixture("extended_module_singleton",
            "module L\n  def greet = :instance\n  def self.greet = :singleton\nend\n#{RUNNER}",
            klass: "L", side: :singleton, closed: false, tainted: [:object_extension]),
    fixture("hook_and_object_extension",
            <<~RUBY, known: false, closed: false, tainted: %i[hook_on_chain object_extension])
              module Installer
                module Overrides; def greet = :over; end
                def self.install(base) = base.prepend(Overrides)
              end
              module Concern5; def self.included(base) = Installer.install(base); end
              class C; def greet = :c; include Concern5; end
              class Runner; def run(x) = x.extend(Installer::Overrides); end
            RUBY
  ].freeze

  # Review round 2 on #3595: a dynamic surface anywhere on the chain, on an object-extended module, and the
  # class macros and constants the tables see only as an opaque name or a mark on a name that is no class.
  ROUND_TWO = [
    fixture("hook_from_a_string_class_eval", "#{OV}class Base\n  class_eval \"def self.inherited(k); super; " \
                                             "k.prepend(Ov); end\"\nend\nclass C < Base; def greet = :c; end\n",
            **SEEN),
    fixture("hook_from_an_iterator", "#{OV}class Base\n  %i[inherited].each { |n| define_singleton_method(n) " \
                                     "{ |k| k.prepend(Ov) } }\nend\nclass C < Base; def greet = :c; end\n", **MIXED),
    fixture("included_hook_from_a_string_class_eval",
            "#{OV}module H; class_eval \"def self.included(k) = k.prepend(Ov)\"; end\n" \
            "class C; def greet = :c; include H; end\n", **SEEN),
    fixture("hook_defined_on_the_constant",
            "#{OV}class Base; def base = 1; end\nBase.define_singleton_method(:inherited) { |k| k.prepend(Ov) }\n" \
            "class C < Base; def greet = :c; end\n",
            closed: false, tainted: %i[hook_on_chain object_extension dynamic_surface]),
    fixture("extended_module_defines_in_an_iterator",
            "module L; %i[greet].each { |n| define_method(n) { :l } }; end\nclass C; def greet = :c; end\n#{RUNNER}",
            truth: THROUGH_RUNNER, **SEEN, tainted: [:object_extension]),
    fixture("extended_module_string_class_eval",
            "module L; class_eval \"def greet = :l\"; end\nclass C; def greet = :c; end\n#{RUNNER}",
            truth: THROUGH_RUNNER, **SEEN, tainted: [:object_extension]),
    fixture("extended_module_hook", "module L0; def greet = :l0; end\nmodule L\n  def self.extended(o) = wire(o)\n  " \
                                    "def self.wire(o) = o.singleton_class.include(L0)\nend\n" \
                                    "class C; def greet = :c; end\n#{RUNNER}",
            truth: THROUGH_RUNNER, **SEEN, known: false, tainted: [:object_extension]),
    fixture("macro_on_a_superclass",
            "class Base\n  def greet = :base\n  def self.mk(n) = define_method(n) { :c }\nend\n" \
            "class C < Base\n  mk :greet\nend\n", **SEEN),
    fixture("macro_in_an_extended_module",
            "#{BASE}module Mac; def mk(*n) = attr_reader(*n); end\nclass C < Base\n  extend Mac\n  mk :greet\nend\n",
            **SEEN, tainted: [:dynamic_surface]),
    fixture("removal_by_an_extended_macro",
            "#{BASE}module Mac; def strip! = remove_method(:greet); end\n" \
            "class C < Base\n  extend Mac\n  def greet = :c\n  strip!\nend\n", **SEEN, tainted: [:dynamic_surface]),
    fixture("removal_on_an_alias_constant",
            "#{BASE}class C < Base; def greet = :c; end\nK = C\nK.remove_method(:greet)\n",
            **SEEN, tainted: [:dynamic_surface]),
    fixture("call_on_a_gem_constant", "class C; def greet = :c; end\nGemThing.send(:setup)\n",
            prelude: "module GemThing; def self.setup = nil; end\n", known: true, closed: true, tainted: []),
    fixture("dynamic_surface_on_an_unrelated_class",
            "class Other; def other = 1; class_eval \"def more = 1\"; end\nclass C; def greet = :c; end\n",
            known: true, closed: true, tainted: []),
    fixture("dynamic_surface_on_an_unrelated_meta_class",
            "Other = Class.new do\n  def other = 1\n  class_eval \"def more = 1\"\nend\nclass C; def greet = :c; end\n",
            known: true, closed: true, tainted: []),
    fixture("extend_on_a_self_scoped_constant",
            "#{L_AND_C}class Holder\n  self::X = C.new\n  self::X.extend(L)\nend\n",
            truth: "Holder::X.method(:greet).owner", **SEEN, tainted: [:dynamic_surface]),
    fixture("removal_on_a_local", "#{BASE}class C < Base; def greet = :c; end\nk = C\nk.remove_method(:greet)\n",
            **UNSEEN),
    fixture("removal_through_const_get",
            "#{BASE}class C < Base; def greet = :c; end\nObject.const_get(:C).send(:remove_method, :greet)\n",
            **UNSEEN),
    fixture("removal_through_self_class",
            "#{BASE}class C < Base\n  def greet = :c\n  def strip = self.class.send(:remove_method, :greet)\nend\n" \
            "C.new.strip\n", **UNSEEN),
    fixture("attr_reader_on_a_local", "#{BASE}class C < Base; end\nk = C\nk.attr_reader(:greet)\n", **UNSEEN),
    fixture("singleton_class_attr_reader",
            "class Base; def self.greet = :base; end\nclass C < Base\n  singleton_class.attr_reader :greet\nend\n",
            side: :singleton, expect: :residual, closed: false, tainted: [:dynamic_surface]),
    fixture("mixin_by_an_extended_macro",
            "module W; def greet = :w; end\nmodule Mac; def wire = prepend(W); end\n" \
            "class C\n  extend Mac\n  def greet = :c\n  wire\nend\n", **UNSEEN),
    fixture("hook_defined_on_the_module_by_name",
            "#{OV}module H; end\ndef H.included(base) = base.prepend(Ov)\nclass C; def greet = :c; include H; end\n",
            closed: false, tainted: [:hook_on_chain])
  ].freeze

  GEM_WRAP = "module GemOver; def greet = :over; end\n" \
             "module GemWrap; def self.included(base) = base.prepend(GemOver); end\n"

  # Two residual classes the convergence review of #3595 named (F1, F2), each closed and wrong.
  CONVERGENCE = [
    # #2483 — `include ::M` below `module Ns` is read as `Ns::M` where both modules exist.
    fixture("absolute_mixin_in_a_namespace", <<~RUBY, klass: "Ns::C", **UNSEEN),
      module M; def greet = :top; end
      module Ns
        module M; def greet = :ns; end
        class C; include ::M; end
      end
    RUBY
    fixture("absolute_prepend_in_a_namespace", <<~RUBY, klass: "Ns::C", **UNSEEN),
      module M; def greet = :top; end
      module Ns
        module M; def greet = :ns; end
        class C; prepend ::M; end
      end
    RUBY
    # An external entry behind the hit runs a hook that prepends ahead of it. Tainting every class with an
    # external ancestor RBS does not know would leave no closed set in a Rails application, so this stays a limit.
    fixture("external_hook_behind_the_hit", "class C; def greet = :c; include GemWrap; end\n",
            prelude: GEM_WRAP, **UNSEEN)
  ].freeze

  BLOCK_CONCERN = "module M\n  extend ActiveSupport::Concern\n  included do\n    def greet = :m\n  end\nend\n" \
                  "class C; def greet = :c; end\n"

  # #3606 — a concern's `included do def` lands on a class whose chain does not hold the concern, because the
  # `include` is spelled in a way the mixin walk does not record. Ruby's owner is the class in each; the set must
  # not be closed, since the `def` it answers is not the one Ruby calls.
  def self.unrecorded_concern(id, mixin)
    fixture("concern_block_#{id}", "#{BLOCK_CONCERN}#{mixin}\n", prelude: CONCERN_PRELUDE, closed: false)
  end

  UNRECORDED_CONCERN_MIXIN = [
    unrecorded_concern("included_in_an_iterator", "[C].each { |k| k.include(M) }"),
    unrecorded_concern("included_through_const_get", "Object.const_get(:C).include(M)"),
    unrecorded_concern("appended_by_send", "M.send(:append_features, C)"),
    unrecorded_concern("included_on_a_local", "klass = C\nklass.include M"),
    unrecorded_concern("included_by_a_helper", "def apply(k) = k.include(M)\napply(C)"),
    unrecorded_concern("included_through_a_method_object", "C.method(:include).call(M)")
  ].freeze

  ALL = (SEEDS + RED_TEAM + EXTENDED_REACH + DYNAMIC_SURFACE + UNSEEN_BY_THE_TABLES + PINS + ROUND_TWO +
         CONVERGENCE + UNRECORDED_CONCERN_MIXIN).freeze
end
