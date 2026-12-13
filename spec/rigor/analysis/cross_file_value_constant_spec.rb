# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"

# Issue #644 — a plain VALUE constant assigned in one file must type in another.
#
# `Scope#in_source_constants` is per-file and was never part of the project seed, so only class-shaped
# constants (a `class` / `module`, and the constant-assigned `Data.define` / `Struct.new` forms that register
# in the discovery pre-pass's class sources) crossed a file boundary; `FOO = :sym` read as `Dynamic[top]`
# everywhere else.
#
# Every positive assertion here is paired with the negative that discriminates it, because the whole design
# is a set of DECLINE rules — a spec that only checked "this one publishes" would pass with a rule that
# published everything, which is the false-positive direction this feature spends its budget avoiding.
RSpec.describe "cross-file value constants" do
  # Runs a project of `files` (name => source), optionally with `sig` written to a project `sig/` directory,
  # and yields the run result. The signature directory is what makes a "correct code" claim checkable: without
  # a declaration the constants below are undefined at runtime, so a rule that fires on one is only arguably
  # wrong.
  def analysed(files, sig)
    Dir.mktmpdir do |dir|
      lib = File.join(dir, "lib")
      FileUtils.mkdir_p(lib)
      files.each { |name, source| File.write(File.join(lib, name), source) }
      options = { "paths" => [lib] }
      options["signature_paths"] = [write_project_sig(dir, sig)] if sig
      yield guarded_run(Rigor::Analysis::Runner.new(
                          configuration: Rigor::Configuration.new(options), cache_store: nil
                        ))
    end
  end

  def write_project_sig(dir, sig)
    signatures = File.join(dir, "sig")
    FileUtils.mkdir_p(signatures)
    File.write(File.join(signatures, "decl.rbs"), sig)
    signatures
  end

  # The `dump.type` messages in source order. The `_sig` variants take an RBS source; every call passes the
  # project as a POSITIONAL hash, so the signature stays positional too — a keyword parameter would swallow a
  # braceless `"b.rb" => …` as keywords.
  def dumps(files, sig = nil)
    analysed(files, sig) do |result|
      result.diagnostics
            .select { |d| d.qualified_rule == "dump.type" }
            .sort_by { |d| [d.path, d.line] }
            .map { |d| d.message.delete_prefix("dump_type: ") }
    end
  end

  def call_rules(files)
    analysed(files, nil) do |result|
      result.diagnostics.map(&:qualified_rule).grep(/\Acall\./)
    end
  end

  # The `flow.always-truthy-condition` sites, as `basename:line` — the rule a value-pinned constant can make
  # fire at a reader that was previously silent.
  def flow_warnings(files, sig = nil)
    analysed(files, sig) do |result|
      result.diagnostics
            .select { |d| d.qualified_rule == "flow.always-truthy-condition" }
            .map { |d| "#{File.basename(d.path)}:#{d.line}" }
            .sort
    end
  end

  describe "the issue's two repros" do
    it "types a bare `FOO = :sym` declared in a sibling file" do
      expect(dumps("b.rb" => "FOO = :sym\n",
                   "a.rb" => "Rigor.dump_type(FOO)\n")).to eq([":sym"])
    end

    it "types `Rails::LOG_LEVEL` from a `module Rails` in a sibling file" do
      expect(dumps("b.rb" => "module Rails\n  LOG_LEVEL = :debug\nend\n",
                   "a.rb" => "Rigor.dump_type(Rails::LOG_LEVEL)\n")).to eq([":debug"])
    end

    it "types the configuration-in-constants case the issue names (`DEFAULT_LIMIT = 50`)" do
      expect(dumps("b.rb" => "DEFAULT_LIMIT = 50\n",
                   "a.rb" => "Rigor.dump_type(DEFAULT_LIMIT)\n")).to eq(["50"])
    end
  end

  describe "the publishable literal kinds" do
    it "publishes each frozen scalar literal by value" do
      declaring = <<~RUBY
        SYM = :s
        INT = 7
        FLT = 0.5
      RUBY
      reader = <<~RUBY
        Rigor.dump_type(SYM)
        Rigor.dump_type(INT)
        Rigor.dump_type(FLT)
      RUBY
      expect(dumps("b.rb" => declaring, "a.rb" => reader)).to eq([":s", "7", "0.5"])
    end

    it "publishes a boolean, and withholds the truthiness warning its readers would otherwise get" do
      # A boolean IS published — the value is real and dispatch may use it. What it must not do is fuel
      # `flow.always-truthy-condition` at a reader whose author never opened the declaration: a feature flag
      # read in ten files would put the warning in all ten. `PublishedConstantGuard` withholds the firing
      # without withdrawing the value, which is the ADR-58 carrier discipline ("a consumer may only ever
      # withhold a firing").
      declaring = "ENABLED = false\n"
      reader = <<~RUBY
        def guard
          return "off" unless ENABLED

          "on"
        end
        Rigor.dump_type(ENABLED)
      RUBY
      expect(dumps("b.rb" => declaring, "a.rb" => reader)).to eq(["false"])
      expect(flow_warnings("b.rb" => declaring, "a.rb" => reader)).to eq([])
    end

    it "DECLINES the mutable and placeholder rvalues, which stay `Dynamic[top]`" do
      # The must-not-fire half. A String / Array / Hash literal is mutable (a sibling file's `NAME << "x"` or
      # `LIST.push` moves the value a published type would pin, and only the DECLARING file's mutation census
      # can see that), the composite two additionally carry the HashShape / Tuple hazard, and `nil` at
      # declaration position is a placeholder far more often than a genuine `NilClass`.
      declaring = <<~RUBY
        NAME = "hello"
        LIST = [1, 2]
        CONF = { a: 1 }
        LATER = nil
        COMPUTED = ENV.fetch("X", nil)
      RUBY
      reader = <<~RUBY
        Rigor.dump_type(NAME)
        Rigor.dump_type(LIST)
        Rigor.dump_type(CONF)
        Rigor.dump_type(LATER)
        Rigor.dump_type(COMPUTED)
      RUBY
      expect(dumps("b.rb" => declaring, "a.rb" => reader)).to eq(["Dynamic[top]"] * 5)
    end

    it "leaves the DECLARING file's own reading untouched — same-file stays value-pinned" do
      # The must-still-succeed pairing for the declines above: a rule that dropped these names from the
      # per-file table too would satisfy every cross-file expectation in this file and break real typing.
      declaring = <<~RUBY
        NAME = "hello"
        LIST = [1, 2]
        Rigor.dump_type(NAME)
        Rigor.dump_type(LIST)
      RUBY
      expect(dumps("b.rb" => declaring)).to eq(['"hello"', "[1, 2]"])
    end
  end

  describe "reassignment" do
    it "keeps a constant two files both assign gradual, and its single-file sibling precise" do
      files = {
        "b.rb" => "DUP = :first\nONLY = :kept\n",
        "c.rb" => "DUP = :second\n",
        "a.rb" => "Rigor.dump_type(DUP)\nRigor.dump_type(ONLY)\n"
      }
      # `ONLY` is the must-still-succeed pairing: it proves the `DUP` decline is the cross-file conflict rule
      # and not the whole table failing to publish in a three-file project.
      expect(dumps(files)).to eq(["Dynamic[top]", ":kept"])
    end

    it "keeps a constant assigned twice in ONE file gradual" do
      files = {
        "b.rb" => "TWICE = :one\nTWICE = :two\nONLY = :kept\n",
        "a.rb" => "Rigor.dump_type(TWICE)\nRigor.dump_type(ONLY)\n"
      }
      expect(dumps(files)).to eq(["Dynamic[top]", ":kept"])
    end

    it "keeps a constant gradual when the SECOND file's rvalue is unfoldable" do
      # The write attribution is collected over every assignment, not only the publishable ones, precisely so
      # an unfoldable write suppresses a foldable one. Without that, `LEVEL` would publish `:debug` while the
      # program actually runs whatever `c.rb` computed.
      files = {
        "b.rb" => "LEVEL = :debug\n",
        "c.rb" => "LEVEL = ENV.fetch(\"LEVEL\", nil)\n",
        "a.rb" => "Rigor.dump_type(LEVEL)\n"
      }
      expect(dumps(files)).to eq(["Dynamic[top]"])
    end
  end

  describe "the truthiness family (PublishedConstantGuard)" do
    let(:config) { "module AppConfig\n  MODE = :production\n  PAGE = 25\nend\nENV_NAME = :development\n" }

    it "withholds every shape whose constancy rests on a constant declared in another file" do
      reader = <<~RUBY
        def production?
          AppConfig::MODE == :production
        end

        def banner
          AppConfig::MODE == :production ? "prod" : "other"
        end

        def paged
          raise "too big" if AppConfig::PAGE > 100

          AppConfig::PAGE
        end

        def present
          return "none" unless AppConfig::PAGE

          "some"
        end

        def local_env?
          %i[development test].include?(ENV_NAME) ? "local" : "remote"
        end

        def maybe_skip
          return "skip" unless production?

          "run"
        end
      RUBY
      # Receiver, argument, bare-predicate and ONE interprocedural hop (`production?`), all withheld.
      expect(flow_warnings("b.rb" => config, "a.rb" => reader)).to eq([])
    end

    it "withholds a predicate that reaches the constant through a project predicate method" do
      # The idiomatic shape: a configuration module exposing `production?`. Every spelling of the callee's
      # owner is one hop — implicit self, explicit `self.`, and an explicit module receiver.
      declaring = <<~RUBY
        module AppConfig
          MODE = :production

          def self.production?
            MODE == :production
          end
        end
      RUBY
      reader = <<~RUBY
        def via_module
          AppConfig.production? ? "prod" : "dev"
        end

        class Runner
          def self.prod?
            AppConfig::MODE == :production
          end

          def self.implicit
            prod? ? "a" : "b"
          end

          def self.explicit
            self.prod? ? "a" : "b"
          end
        end
      RUBY
      expect(flow_warnings("b.rb" => declaring, "a.rb" => reader)).to eq([])
    end

    it "resolves the callee's owner from the receiver's TYPE, not the spelling" do
      # `Inner.production?` inside `module Outer` is `Outer::Inner`. Keying the singleton table on the bare
      # `Inner` missed it — a NEW warning on completely ordinary code, and the same defect family #635 fixed
      # in `Narrowing`. A call-chain receiver falls out of the same resolution: `Nominal[KlassConfig]`.
      reader = <<~RUBY
        module Outer
          module Inner
            def self.production?
              AppConfig::MODE == :production
            end
          end

          def self.relative = Inner.production? ? 1 : 2
          def self.qualified = Outer::Inner.production? ? 1 : 2
        end

        class KlassConfig
          def production?
            AppConfig::MODE == :production
          end
        end

        def chained = KlassConfig.new.production? ? 1 : 2
      RUBY
      expect(flow_warnings("b.rb" => "module AppConfig\n  MODE = :production\nend\n", "a.rb" => reader)).to eq([])
    end

    it "reads the shadowing module's table, not a same-named top-level one" do
      # The other direction of the same defect: `Config.ready?` inside `module App` is `App::Config.ready?`,
      # which reads no published constant, so this MUST keep firing. Resolving by spelling withheld it.
      reader = <<~RUBY
        module Config
          def self.ready? = AppConfig::MODE == :production
        end

        module App
          module Config
            def self.ready? = true
          end

          def self.check = Config.ready? ? "y" : "n"
        end
      RUBY
      expect(flow_warnings("b.rb" => "module AppConfig\n  MODE = :production\nend\n", "a.rb" => reader))
        .to eq(["a.rb:10"])
    end

    it "does NOT withhold an unrelated same-named constant this file happens to declare" do
      # The local exemption is an exemption, so over-answering it UN-withholds. A `Local::MODE` here must not
      # license a firing on a read of `AppConfig::MODE`, which the reader's author still cannot see.
      declaring = "module AppConfig\n  MODE = :production\nend\n"
      reader = <<~RUBY
        module Local
          MODE = :other
        end

        def reads_appconfig
          AppConfig::MODE == :production ? "prod" : "dev"
        end
      RUBY
      expect(flow_warnings("b.rb" => declaring, "a.rb" => reader)).to eq([])
    end

    it "keeps firing on a namespaced constant this file owns, read bare or qualified" do
      # The other side of that exactness: an owner reading its OWN nested constant must still fire, whichever
      # spelling it uses. A qualified-only exemption would lose the bare read, a segment-only one the case
      # above.
      source = <<~RUBY
        module Owner
          OWNED = :here

          def self.bare
            OWNED == :here ? "y" : "n"
          end

          def self.qualified
            Owner::OWNED == :here ? "y" : "n"
          end
        end
      RUBY
      expect(flow_warnings("b.rb" => source)).to eq(["b.rb:5", "b.rb:9"])
    end

    it "exempts a relative-qualified read of a constant this file owns" do
      # The exemption matches the names a reference resolves to where it is written, not the spelling: inside
      # `module AppConfig` the reference `Nested::X` IS this file's `AppConfig::Nested::X`, so both spellings
      # keep firing.
      source = <<~RUBY
        module AppConfig
          module Nested
            X = :here
          end

          def self.relative = Nested::X == :here ? "y" : "n"
          def self.full = AppConfig::Nested::X == :here ? "y" : "n"
        end
      RUBY
      expect(flow_warnings("b.rb" => source)).to eq(["b.rb:6", "b.rb:7"])
    end

    it "reads the local exemption from the CENSUS, so a `self::` write counts as this file's own" do
      # `self::TAG =` is invisible to the typed per-file constant walk and visible to the census. Deriving
      # the exemption from the census is what keeps this a same-file firing rather than a withheld one.
      source = <<~RUBY
        module SelfOwner
          self::TAG = :here

          def self.check
            SelfOwner::TAG == :here ? "y" : "n"
          end
        end
      RUBY
      expect(flow_warnings("b.rb" => source)).to eq(["b.rb:5"])
    end

    it "keeps firing when the constant is declared in the reader's OWN file" do
      # The must-still-fire pairing: the guard turns on "another file", not on "a constant". A gate that
      # silenced the rule outright would satisfy every expectation above and destroy a real rule.
      source = <<~RUBY
        LOCAL_MODE = :production
        LOCAL_FLAG = false

        def compare
          LOCAL_MODE == :production ? "prod" : "other"
        end

        def guard
          return "off" unless LOCAL_FLAG

          "on"
        end
      RUBY
      expect(flow_warnings("b.rb" => source)).to eq(["b.rb:5", "b.rb:9"])
    end

    it "keeps firing on a constant-free predicate in a project that publishes constants" do
      # The second must-still-fire: the rule is untouched for everything that is not constant-rooted, even
      # in a file whose project seeds a published table.
      reader = <<~RUBY
        def plain
          x = 1
          x ? "always" : "never"
        end

        def flagged
          flag = false
          return "off" unless flag

          "on"
        end
      RUBY
      expect(flow_warnings("b.rb" => config, "a.rb" => reader)).to eq(["a.rb:3", "a.rb:8"])
    end
  end

  # Issue #667 — a value the reader COPIED out of such a constant before branching on it. A copy has no
  # spelling the syntactic root walk can recognise, so the provenance is stamped where the copy happens and
  # travels with the value: on the `Scope` flow carrier for a local / ivar, and on a per-file census table
  # for a same-file constant alias, which is not flow at all. Every withholding below is paired with the
  # same shape copied from a constant the reading file DECLARES, which must keep firing — without that
  # pairing the change would be indistinguishable from disabling the rule.
  describe "a value copied out of a published constant (#667)" do
    let(:config) { "module AppConfig\n  MODE = :production\nend\n" }

    it "withholds the three copy shapes the issue names" do
      reader = <<~RUBY
        class Reader
          MODE2 = AppConfig::MODE

          def initialize
            @mode = AppConfig::MODE
          end

          def local_copy
            m = AppConfig::MODE
            m == :production ? "prod" : "dev"
          end

          def ivar_copy
            @mode == :production ? "prod" : "dev"
          end

          def alias_copy
            MODE2 == :production ? "prod" : "dev"
          end
        end
      RUBY
      expect(flow_warnings("b.rb" => config, "a.rb" => reader)).to eq([])
    end

    it "keeps firing on the same three shapes copied from a constant this file declares" do
      # The must-still-fire half, shape for shape. The guard turns on "the value came from another file",
      # never on "the value came from a constant".
      source = <<~RUBY
        class Own
          OWN_MODE = :production
          OWN_ALIAS = OWN_MODE

          def initialize
            @own = OWN_MODE
          end

          def local_copy
            m = OWN_MODE
            m == :production ? "prod" : "dev"
          end

          def ivar_copy
            @own == :production ? "prod" : "dev"
          end

          def alias_copy
            OWN_ALIAS == :production ? "prod" : "dev"
          end
        end
      RUBY
      expect(flow_warnings("b.rb" => source)).to eq(["b.rb:11", "b.rb:15", "b.rb:19"])
    end

    it "keeps firing on a local the reading file assigned a literal of its own" do
      # The issue's own gate line: `m = :production; m == :production` is a fold the author can see whole,
      # in a project that publishes a constant of the same value.
      reader = <<~RUBY
        def own_literal
          m = :production
          m == :production ? "prod" : "dev"
        end
      RUBY
      expect(flow_warnings("b.rb" => config, "a.rb" => reader)).to eq(["a.rb:3"])
    end

    it "drops the mark when the copy is rebound" do
      # The carrier is flow state keyed on a rebindable binding, which is what makes it right for a copy and
      # wrong for #644's project-wide fact. A later write is flow the author CAN see, so the rule returns.
      reader = <<~RUBY
        def rebound
          m = AppConfig::MODE
          m = :production
          m == :production ? "prod" : "dev"
        end

        class Holder
          def initialize
            @mode = AppConfig::MODE
          end

          def overwrite
            @mode = :production
            @mode == :production ? "prod" : "dev"
          end
        end
      RUBY
      # `flow_warnings` sorts as strings, so `a.rb:14` precedes `a.rb:4`.
      expect(flow_warnings("b.rb" => config, "a.rb" => reader)).to eq(["a.rb:14", "a.rb:4"])
    end

    it "withholds when only ONE arm of a join copied the constant" do
      # The mark unions at a join, the opposite of ADR-58's intersection and for the opposite reason: the
      # mark only ever withholds, so keeping it where either arm copied is the false-positive-safe merge.
      reader = <<~RUBY
        def joined(cond)
          if cond
            m = AppConfig::MODE
          else
            m = :production
          end
          m == :production ? "prod" : "dev"
        end
      RUBY
      expect(flow_warnings("b.rb" => config, "a.rb" => reader)).to eq([])
    end

    it "withholds across a second local hop" do
      # `b = a` copies a marked local, and the guard reads the mark through the binding the same way it
      # reads a constant reference — so a rename does not un-withhold.
      reader = <<~RUBY
        def two_hops
          a = AppConfig::MODE
          b = a
          b == :production ? "prod" : "dev"
        end
      RUBY
      expect(flow_warnings("b.rb" => config, "a.rb" => reader)).to eq([])
    end

    it "keeps firing on an alias of a constant the reading file declares" do
      # The alias table asks its source's foreignness by the names the source resolves to where the alias is
      # written, so a same-file rename chain stays fully reportable.
      source = <<~RUBY
        module Owner
          FIRST = :here
          SECOND = FIRST

          def self.check = SECOND == :here ? "y" : "n"
        end
      RUBY
      expect(flow_warnings("b.rb" => source)).to eq(["b.rb:5"])
    end

    it "keeps firing on an alias whose own name is reassigned in the same file" do
      # A name written twice is not a rename of anything the census can pin, exactly as it is unpublishable:
      # the second write retracts the alias record, and the reader is back to a fold it can see.
      reader = <<~RUBY
        ALIASED = AppConfig::MODE
        ALIASED = :production

        def check = ALIASED == :production ? "y" : "n"
      RUBY
      expect(flow_warnings("b.rb" => config, "a.rb" => reader)).to eq(["a.rb:4"])
    end

    it "withholds ivar compound-write copies (#3456)" do
      # Issue #3456 — `@y ||= MODE` copies the published constant through a compound write, which
      # rebound the ivar without the stamp the plain write carries, so the very next read reported.
      # The `&&=` and operator-write spellings copy through the same path and stamp the same way.
      config_with_step = "module AppConfig\n  MODE = :production\n  STEP = 1\nend\n"
      reader = <<~RUBY
        class K
          def chk
            @y ||= AppConfig::MODE
            @y == :production ? 1 : 2
          end

          def chk_and
            @flag = true
            @flag &&= AppConfig::MODE
            @flag == :production ? 1 : 2
          end

          def chk_op
            @count = 0
            @count += AppConfig::STEP
            @count == 1 ? 1 : 2
          end
        end
      RUBY
      expect(flow_warnings("b.rb" => config_with_step, "a.rb" => reader)).to eq([])
    end

    it "keeps firing on a compound write of a constant this file declares (#3456)" do
      source = <<~RUBY
        class K
          OWN = :production

          def chk
            @y ||= OWN
            @y == :production ? 1 : 2
          end
        end
      RUBY
      expect(flow_warnings("b.rb" => source)).to eq(["b.rb:6"])
    end

    it "withholds local and cvar compound-write copies, and drops the mark on a plain rebound (#3456)" do
      reader = <<~RUBY
        class K
          def local_copy
            m = nil
            m ||= AppConfig::MODE
            m == :production ? 1 : 2
          end

          def cvar_copy
            @@y = nil
            @@y ||= AppConfig::MODE
            @@y == :production ? 1 : 2
          end

          def rebound
            @y ||= AppConfig::MODE
            @y = :production
            @y == :production ? 1 : 2
          end
        end
      RUBY
      expect(flow_warnings("b.rb" => config, "a.rb" => reader)).to eq(["a.rb:17"])
    end

    # Round 1 (F3) — a `||=` over a proven truthy old value never takes the copy, so stamping
    # it would withhold a fold this file can see; the same-file comparison still fires.
    it "keeps firing on a ||=-over-proven-value copy (#3456 review)" do
      reader = <<~RUBY
        class K
          def chk
            @y = :local
            @y ||= AppConfig::MODE
            @y == :local ? 1 : 2
          end
        end
      RUBY

      expect(flow_warnings("b.rb" => config, "a.rb" => reader)).to eq(["a.rb:5"])
    end

    it "keeps firing on an &&=-over-proven-nil copy (#3456 review)" do
      reader = <<~RUBY
        class K
          def chk
            @y = nil
            @y &&= AppConfig::MODE
            @y == nil ? 1 : 2
          end
        end
      RUBY

      expect(flow_warnings("b.rb" => config, "a.rb" => reader)).to eq(["a.rb:5"])
    end

    it "leaves the copied value itself intact" do
      # The carrier discipline: the withholding may only remove a firing, never the value. `m` still types
      # `:production`, so dispatch, argument typing and `call.undefined-method` keep the precision #644
      # published the constant for.
      reader = <<~RUBY
        def copy
          m = AppConfig::MODE
          Rigor.dump_type(m)
        end
      RUBY
      expect(dumps("b.rb" => config, "a.rb" => reader)).to eq([":production"])
    end
  end

  # Issue #3443 — the class-variable twin of #667's ivar copy. The write and the read sit in different method
  # bodies, so the provenance rides the class-cvar census (`ScopeIndexer::PublishedConstantCvars`) and is stamped
  # on the seed at method entry; a same-method copy is stamped at the write. Each withholding is paired with a
  # shape that must keep firing.
  describe "a class variable copied out of a published constant (#3443)" do
    let(:config) { "MODE = :production\n" }

    it "withholds the issue's two rows, a cvar written in one singleton method and read in another" do
      reader = <<~RUBY
        class K
          def self.setup
            @@y = MODE == :production
          end

          def self.chk = @@y ? 1 : 2
        end

        class L
          def self.setup
            @@z = MODE
          end

          def self.chk = @@z == :production ? 1 : 2
        end
      RUBY
      expect(flow_warnings("a.rb" => config, "c.rb" => reader)).to eq([])
    end

    it "withholds a cvar written and read in instance methods" do
      reader = <<~RUBY
        class K
          def setup
            @@y = MODE
          end

          def chk = @@y == :production ? 1 : 2
        end
      RUBY
      expect(flow_warnings("a.rb" => config, "c.rb" => reader)).to eq([])
    end

    it "withholds when the copy is a class-body write the seed joins" do
      # The class body's `@@y = MODE` only joins the `def` write's entry, which alone would seed `:production`.
      reader = <<~RUBY
        class K
          @@y = MODE

          def self.reset
            @@y = :production
          end

          def self.chk = @@y == :production ? 1 : 2
        end
      RUBY
      expect(flow_warnings("a.rb" => config, "c.rb" => reader)).to eq([])
    end

    it "withholds when the copy is an `@@y ||= MODE` the seed does not type" do
      reader = <<~RUBY
        class K
          def self.setup
            @@y = :production
          end

          def self.default
            @@y ||= MODE
          end

          def self.chk = @@y == :production ? 1 : 2
        end
      RUBY
      expect(flow_warnings("a.rb" => config, "c.rb" => reader)).to eq([])
    end

    it "withholds in a subclass whose seed the superclass's copy joins" do
      # Ruby keeps one slot for the tree, and the class-cvar seed is joined along it, so the mark is too.
      reader = <<~RUBY
        class Base
          def self.setup
            @@y = MODE
          end
        end

        class Sub < Base
          def self.reset
            @@y = :production
          end

          def self.chk = @@y == :production ? 1 : 2
        end
      RUBY
      expect(flow_warnings("a.rb" => config, "c.rb" => reader)).to eq([])
    end

    it "withholds a copy read in the method that made it" do
      reader = <<~RUBY
        class K
          def self.chk
            @@y = MODE
            @@y == :production ? 1 : 2
          end
        end
      RUBY
      expect(flow_warnings("a.rb" => config, "c.rb" => reader)).to eq([])
    end

    it "keeps firing on a cvar copied from a constant this file declares, or seeded from a literal" do
      source = <<~RUBY
        class Own
          OWN = :production

          def self.setup
            @@y = OWN
          end

          def self.chk = @@y == :production ? 1 : 2
        end

        class Lit
          def self.setup
            @@y = :production
          end

          def self.chk = @@y == :production ? 1 : 2
        end
      RUBY
      expect(flow_warnings("a.rb" => config, "c.rb" => source)).to eq(["c.rb:16", "c.rb:8"])
    end

    it "drops the mark when the method rebinds the cvar before the test" do
      reader = <<~RUBY
        class K
          def self.setup
            @@y = MODE
          end

          def self.chk
            @@y = :production
            @@y == :production ? 1 : 2
          end
        end
      RUBY
      expect(flow_warnings("a.rb" => config, "c.rb" => reader)).to eq(["c.rb:8"])
    end
  end

  describe "write forms the conflict rule must see" do
    # Each of these is a SECOND assignment to a name another file publishes. If the census cannot see the
    # form, the name publishes a value the program does not have — the conflict rule bypassed rather than a
    # precision loss. `KEPT` is the must-still-publish control in every case: it proves the `Dynamic[top]`
    # is this rule and not the whole table failing.
    def duel(second_writer)
      dumps("b.rb" => "LIMIT = 50\nKEPT = :kept\n",
            "c.rb" => second_writer,
            "a.rb" => "Rigor.dump_type(LIMIT)\nRigor.dump_type(KEPT)\n")
    end

    it "sees `self::LIMIT =` inside the namespace it targets" do
      expect(dumps("b.rb" => "module N\n  LIMIT = 50\nend\nKEPT = :kept\n",
                   "c.rb" => "module N\n  self::LIMIT = 7\nend\n",
                   "a.rb" => "Rigor.dump_type(N::LIMIT)\nRigor.dump_type(KEPT)\n"))
        .to eq(["Dynamic[top]", ":kept"])
    end

    it "sees a constant target under a multiple assignment" do
      expect(duel("LIMIT, OTHER = 7, 8\n")).to eq(["Dynamic[top]", ":kept"])
    end

    it "sees the inner write of an assignment chain" do
      expect(duel("OUTER = LIMIT = 7\n")).to eq(["Dynamic[top]", ":kept"])
    end

    it "sees an operator / `||=` / `&&=` constant write" do
      expect(duel("LIMIT += 1\n")).to eq(["Dynamic[top]", ":kept"])
      expect(duel("LIMIT ||= 7\n")).to eq(["Dynamic[top]", ":kept"])
      expect(duel("LIMIT &&= 7\n")).to eq(["Dynamic[top]", ":kept"])
    end
  end

  # Issue #705 — `self::LIMIT = …` names whatever `self` is, and a `class_eval`-family block swaps `self` for
  # the receiver while leaving `Module.nesting` alone. Charging the lexical enclosure gets BOTH halves wrong at
  # once: the name the write did touch keeps publishing a value a second writer replaced, and the name it did
  # not stops publishing one nothing conflicts with. Both halves are asserted, and the declines are paired
  # with the ordinary block that must still charge the enclosure.
  #
  # Where the block's `self` is OPAQUE the second half no longer holds, by #668: such a write reaches every
  # namespace, so retracting the enclosure's name too is not a mis-keying but the honest answer.
  describe "`self::` under a block that rebinds `self`" do
    # `module N` in the reader's project, plus the `KEPT` control that proves a `Dynamic[top]` is this rule
    # and not the whole table failing.
    def eval_duel(second_writer, read)
      dumps("b.rb" => "class Other\nend\nmodule N\n  LIMIT = 50\nend\nKEPT = :kept\n",
            "c.rb" => second_writer,
            "a.rb" => "Rigor.dump_type(#{read})\nRigor.dump_type(KEPT)\n")
    end

    it "charges the RECEIVER's namespace for a `self::` write inside its `class_eval`" do
      expect(dumps("b.rb" => "class Other\n  LIMIT = 50\nend\nKEPT = :kept\n",
                   "c.rb" => "module N\n  Other.class_eval { self::LIMIT = 7 }\nend\n",
                   "a.rb" => "Rigor.dump_type(Other::LIMIT)\nRigor.dump_type(KEPT)\n"))
        .to eq(["Dynamic[top]", ":kept"])
    end

    it "does NOT charge the lexical enclosure for that write" do
      expect(eval_duel("module N\n  Other.class_eval { self::LIMIT = 7 }\nend\n", "N::LIMIT"))
        .to eq(["50", ":kept"])
    end

    # Superseded by #668, in the direction that issue argues for. The receiver names no class, so `self` is
    # opaque and the write reaches SOME namespace's `LIMIT` — the enclosing `N` included. The census files it
    # under the wildcard, which retracts every `LIMIT` rather than the enclosure alone, so what this example
    # now discriminates is that the retraction is not the lexical-enclosure keying #705 removed: a name with
    # a different last segment is untouched by the same write.
    it "retracts every `LIMIT` for a `class_eval` whose receiver names no class, and only `LIMIT`" do
      opaque = "module N\n  target = Other\n  target.class_eval { self::LIMIT = 7 }\nend\n"
      expect(eval_duel(opaque, "N::LIMIT")).to eq(["Dynamic[top]", ":kept"])
      expect(dumps("b.rb" => "class Other\nend\nmodule N\n  OTHER = 50\nend\nKEPT = :kept\n", "c.rb" => opaque,
                   "a.rb" => "Rigor.dump_type(N::OTHER)\nRigor.dump_type(KEPT)\n"))
        .to eq(["50", ":kept"])
    end

    it "does not charge the enclosure for a `self::` write inside a `Class.new` block" do
      expect(eval_duel("module N\n  Made = Class.new { self::LIMIT = 7 }\nend\n", "N::LIMIT"))
        .to eq(["50", ":kept"])
    end

    it "still charges the enclosure for a `self::` write inside an ORDINARY block, which keeps `self`" do
      expect(eval_duel("module N\n  [1].each { self::LIMIT = 7 }\nend\n", "N::LIMIT"))
        .to eq(["Dynamic[top]", ":kept"])
    end

    # `Object` is the one owner whose constants ARE the top-level ones. Keying `Object::LIMIT` files this
    # write beside the sibling's plain `LIMIT` instead of on top of it, and the conflict between the two
    # goes undetected — the direction a value gets published that the program may not have.
    it "spells an `Object` owner BARE, so a sibling's plain write still conflicts with it" do
      expect(dumps("b.rb" => "Object.class_eval { self::LIMIT = 7 }\n",
                   "c.rb" => "LIMIT = 50\nKEPT = :kept\n",
                   "a.rb" => "Rigor.dump_type(LIMIT)\nRigor.dump_type(KEPT)\n"))
        .to eq(["Dynamic[top]", ":kept"])
    end
  end

  # Issue #705 — a write whose base is not statically nameable renders in this census as the bare trailing
  # segment: `[Foo].each { |k| k::X = 1 }` creates `Foo::X` and is filed under `X`. Publishing a VALUE there is
  # a guess a flow rule then concludes from, and the site's "over-suppressing is the safe direction" reading
  # does not cover it because it is not suppressing at all. The NAME still enters the census: on THIS side a
  # decline would leave another file's value for the name trusted, which is the risky direction rather than
  # the gradual one.
  describe "a write whose base no name reaches" do
    # `X` is DECLARED, so every read below is correct code and a diagnostic on one is a false positive.
    let(:declared_x) { "class Foo\nend\n\nX: Integer\n" }
    let(:dynamic_write) { "class Foo\nend\n[Foo].each { |k| k::X = 1 }\n" }

    it "publishes no value under the bare name the render falls back to" do
      expect(dumps({ "b.rb" => dynamic_write, "a.rb" => "Rigor.dump_type(X)\n" }, declared_x))
        .to eq(["Integer"])
    end

    it "leaves a comparison against it unfolded in the WRITING file, which the guard does not withhold" do
      expect(dumps({ "b.rb" => "#{dynamic_write}Rigor.dump_type(X == 2)\n" }, declared_x)).to eq(["bool"])
    end

    it "does not fire the truthiness rule on correct code in the WRITING file" do
      source = "#{dynamic_write}def check\n  :two if X == 2\nend\ndef seen\n  :yes if X\nend\n"
      expect(flow_warnings({ "b.rb" => source }, declared_x)).to be_empty
    end

    # The arm a full decline would fail. The write may still be the top-level `X` — that is exactly the case
    # where the bare render is not a guess — so the name stays censused and no value for it is trusted.
    it "still counts the name as WRITTEN, retracting a value another file publishes for it" do
      expect(dumps("b.rb" => dynamic_write,
                   "c.rb" => "X = 5\nKEPT = :kept\n",
                   "a.rb" => "Rigor.dump_type(X)\nRigor.dump_type(KEPT)\n"))
        .to eq(["Dynamic[top]", ":kept"])
    end

    # Must-still-succeed: the statically-written twin publishes, and its reader is still withheld from the
    # truthiness rule — so the arms above cannot pass by publication having stopped working.
    it "still publishes a statically-written scalar and still withholds it from the rule" do
      files = { "b.rb" => "class Foo\n  X = 1\nend\n",
                "a.rb" => "Rigor.dump_type(Foo::X)\n:two if Foo::X == 2\n" }
      expect(dumps(files)).to eq(["1"])
      expect(flow_warnings(files)).to be_empty
    end
  end

  # Issue #710 residue 1 — the fallback above is right for a base no name reaches, and `Class.new { … }` is
  # not one: the block's class is named by the constant write it is the rvalue of, which is the recognition
  # `meta_new_block_body` already performs for the block-as-method walk. Keying the write there stops it
  # retracting a SIBLING file's scalar of the same last segment.
  describe "a `self::` write inside a `Class.new` an enclosing write names" do
    let(:sibling) { { "c.rb" => "X = 5\nKEPT = :kept\n", "a.rb" => "Rigor.dump_type(X)\nRigor.dump_type(KEPT)\n" } }

    it "keys the write under the constant that names the class, sparing a sibling's scalar" do
      expect(dumps(sibling.merge("b.rb" => "module N\n  Made = Class.new { self::X = 7 }\nend\n")))
        .to eq(["5", ":kept"])
    end

    it "keys a `Struct.new` block's write the same way" do
      expect(dumps(sibling.merge("b.rb" => "module N\n  Row = Struct.new(:a) do\n    self::X = [1]\n  end\nend\n")))
        .to eq(["5", ":kept"])
    end

    # Must-still-retract: where the class really is unnameable the bare fallback — and the retraction it
    # buys — has to stay, or this change trades one wrong answer for a worse one.
    it "still retracts for a `class_eval` receiver no name reaches" do
      expect(dumps(sibling.merge("b.rb" => "class Other\nend\nt = Other\nt.class_eval { self::X = 7 }\n")))
        .to eq(["Dynamic[top]", ":kept"])
    end

    it "keys `self::X` inside a NAMED receiver's `instance_eval` under it — `Other::X`, sparing `X`" do
      # `instance_eval` rebinds `self` to the receiver exactly like `class_eval` for the
      # `self`-anchored facts this census reads, so `Other.instance_eval { self::X = 7 }`
      # writes `Other::X` — provably not the top-level `X` the sibling publishes.
      expect(dumps(sibling.merge("b.rb" => "class Other\nend\nOther.instance_eval { self::X = 7 }\n")))
        .to eq(["5", ":kept"])
    end

    it "still retracts for an `instance_eval` receiver no name reaches" do
      # `t.instance_eval`'s self is whatever `t` holds — `Object` included — so the
      # `self::X` write could still be the top-level `X`, and the retraction stays.
      expect(dumps(sibling.merge("b.rb" => "t = Other\nt.instance_eval { self::X = 7 }\n")))
        .to eq(["Dynamic[top]", ":kept"])
    end

    # A path write's rvalue is registered under the ANONYMOUS name, not the constant's
    # (`meta_new_block_body` takes a `ConstantWriteNode` only), so this walk must not name it either.
    it "still retracts where a constant PATH write holds the `Class.new`" do
      expect(dumps(sibling.merge("b.rb" => "module N\nend\nN::Made = Class.new { self::X = 7 }\n")))
        .to eq(["Dynamic[top]", ":kept"])
    end

    it "publishes the write's own value under the name the enclosing write gives it" do
      expect(dumps("b.rb" => "module N\n  Made = Class.new { self::X = 7 }\nend\n",
                   "a.rb" => "Rigor.dump_type(N::Made::X)\n"))
        .to eq(["7"])
    end
  end

  # Issue #710 residue 2 — `local_constant_names` is the "this file declared it" exemption from #644's
  # withholding guard, and it was fed from the same census record. A write through an unnameable base
  # therefore exempted a name the file never declared: the census must keep it (another file's value for it
  # is not to be trusted) and the exemption must not.
  describe "the local-declaration exemption under an unnameable base" do
    let(:published) { "module Cfg\n  X = true\nend\n" }
    let(:dynamic_write) { "class Foo\nend\n[Foo].each { |k| k::X = 1 }\n" }
    let(:reader) { "module Cfg\n  def self.chk = (:a if X)\nend\n" }

    it "does not exempt a name only an unnameable-base write touched" do
      expect(flow_warnings("c.rb" => published, "b.rb" => "#{dynamic_write}#{reader}")).to be_empty
    end

    # Must-still-succeed: the exemption still applies to a name the file genuinely assigns, or this change
    # would pass by having disabled the rule.
    it "still exempts a name the reading file itself declares" do
      expect(flow_warnings("c.rb" => published, "b.rb" => "module Cfg\n  X = true\nend\n#{reader}"))
        .to eq(["b.rb:5"])
    end

    it "still withholds a published constant from a file that does not write it" do
      expect(flow_warnings("c.rb" => published, "b.rb" => reader)).to be_empty
    end

    # And the census half is untouched: the bare name still counts as written, so no sibling value publishes.
    it "still retracts a sibling file's value for the bare name" do
      expect(dumps("b.rb" => dynamic_write,
                   "c.rb" => "X = 5\nKEPT = :kept\n",
                   "a.rb" => "Rigor.dump_type(X)\nRigor.dump_type(KEPT)\n"))
        .to eq(["Dynamic[top]", ":kept"])
    end
  end

  # Issue #668 — a DYNAMIC constant target (`k::LIMIT = 7`, whose left side is a runtime expression) can
  # create `Anything::LIMIT` and can never create the top-level `LIMIT`. Filing it under the bare last
  # segment therefore suppressed the one name the form cannot write while leaving published every name it
  # can — the stale-value failure the census was built to prevent, arrived at through the fallback meant to
  # be its safe direction. The wildcard key retracts the whole family instead: more readers go gradual, and
  # none keeps a value such a write may already have replaced.
  describe "a dynamic constant target" do
    # The issue's repro. Requiring `b` then `c`, Ruby has `LIMIT == :top` and `Foo::LIMIT == 7`; the
    # pre-#668 answers were `Dynamic[top]` for the first (suppressed, though nothing dynamic can write it)
    # and `50` for the second (published, though it was just overwritten). The precise answer was the wrong
    # one, which is what makes this worth more than a precision nit.
    let(:repro) do
      { "b.rb" => "module Foo\n  LIMIT = 50\nend\nLIMIT = :top\n",
        "c.rb" => "k = Foo\nk::LIMIT = 7\n",
        "a.rb" => "Rigor.dump_type(LIMIT)\nRigor.dump_type(Foo::LIMIT)\n" }
    end

    it "answers gradual for the namespaced name the write can reach, and for the bare one" do
      expect(dumps(repro)).to eq(["Dynamic[top]", "Dynamic[top]"])
    end

    # The retraction is scoped to the segment the write names, not to every constant: an over-approximation
    # this wide would take the whole table down with one `k::X = 1` anywhere in a project.
    it "retracts nothing whose last segment the write does not name" do
      expect(dumps("b.rb" => "module Foo\n  OTHER = 50\nend\nKEPT = :kept\n",
                   "c.rb" => "k = Foo\nk::LIMIT = 7\n",
                   "a.rb" => "Rigor.dump_type(Foo::OTHER)\nRigor.dump_type(KEPT)\n"))
        .to eq(["50", ":kept"])
    end

    # Must-still-succeed: the same project WITHOUT the dynamic write publishes, so the two arms above cannot
    # pass by publication having stopped working for a namespaced name.
    it "still publishes the single-declarer `Foo::LIMIT = 50`" do
      expect(dumps("b.rb" => "module Foo\n  LIMIT = 50\nend\nLIMIT = :top\n",
                   "a.rb" => "Rigor.dump_type(LIMIT)\nRigor.dump_type(Foo::LIMIT)\n"))
        .to eq([":top", "50"])
    end

    # A dynamic write is not a declaration, so it publishes nothing of its own under any name — and with no
    # censused name sharing its segment there is nothing for it to retract either.
    it "publishes and retracts nothing in a project with no matching last segment" do
      expect(dumps("b.rb" => "class Foo\nend\nk = Foo\nk::LIMIT = 7\nKEPT = :kept\n",
                   "a.rb" => "Rigor.dump_type(KEPT)\n"))
        .to eq([":kept"])
    end
  end

  describe "lexical resolution" do
    it "does not let a top-level constant answer a nested read that has its own" do
      files = {
        "b.rb" => "KEY = :top\nmodule Inner\n  KEY = :nested\nend\n",
        "a.rb" => "module Inner\n  Rigor.dump_type(KEY)\nend\nRigor.dump_type(KEY)\n"
      }
      expect(dumps(files)).to eq([":nested", ":top"])
    end
  end

  # Issue #1290 — a candidate the census records as written is where Ruby's lookup stops, even when no source
  # types it. Another file's `App::LIMIT = { n: 1 }` publishes nothing, so every source missed the candidate
  # and the ladder moved on to a published top-level `LIMIT = 5`: `5` for Ruby's `{ n: 1 }`, and a
  # `call.undefined-method` on correct code. The stop answers `Dynamic[top]`. Each positive is paired with a
  # control whose runtime answer IS the lower rung, where the precise answer stays.
  describe "a written candidate no source types (#1290)" do
    let(:top_limit) { { "a.rb" => "LIMIT = 5\n" } }
    let(:app_limit) { { "c.rb" => "module App\n  LIMIT = { n: 1 }\nend\n" } }

    it "stops the nesting rung at another file's unpublishable write" do
      # Runtime: `{ n: 1 }` inside `App`, `5` at the top level.
      files = top_limit.merge(app_limit,
                              "b.rb" => "module App\n  Rigor.dump_type(LIMIT)\nend\nRigor.dump_type(LIMIT)\n")
      expect(dumps(files)).to eq(["Dynamic[top]", "5"])
    end

    it "does not report a call on the nested constant's value" do
      expect(call_rules(top_limit.merge(app_limit, "b.rb" => "module App\n  LIMIT.fetch(:n)\nend\n"))).to eq([])
    end

    it "keeps the lower rung for a written name the read never tries" do
      # Runtime: `5` for both. `Other::LIMIT` is off `App`'s lookup path, and `Outer::App` is not `App`: a
      # census name that only ENDS like a candidate does not stop it.
      files = top_limit.merge(
        "c.rb" => "module Other\n  LIMIT = { n: 1 }\nend\nmodule App\n  LIMIT = { n: 1 }\nend\n",
        "b.rb" => "module Outer\n  module App\n    Rigor.dump_type(LIMIT)\n  end\nend\n" \
                  "module Mine\n  Rigor.dump_type(LIMIT)\nend\n"
      )
      expect(dumps(files)).to eq(%w[5 5])
    end

    it "stops the ancestor rung at a superclass's unpublishable write" do
      # Runtime: `{ n: 1 }` in `Sub` (Ruby consults `Base::LIMIT` before the top level), `5` in `Other`.
      files = top_limit.merge(
        "c.rb" => "class Base\n  LIMIT = { n: 1 }\nend\n",
        "b.rb" => "class Sub < Base\n  Rigor.dump_type(LIMIT)\nend\nclass Other\n  Rigor.dump_type(LIMIT)\nend\n"
      )
      expect(dumps(files)).to eq(["Dynamic[top]", "5"])
    end

    it "stops a top-level body's first rung at the top-level write" do
      # Runtime: `{ n: 1 }` — a top-level `def` resolves `TOP` at the top level whoever calls it.
      files = {
        "a.rb" => "TOP = { n: 1 }\nmodule Plug\n  TOP = 5\nend\n",
        "b.rb" => "def read_top = TOP\nmodule Plug\n  Rigor.dump_type(read_top)\nend\n"
      }
      expect(dumps(files)).to eq(["Dynamic[top]"])
    end

    it "stops a top-level body's caller-derived rungs at the caller's own write" do
      # Ruby raises `NameError`: the top-level `def` resolves `TOP` at the top level, where nothing writes it. The
      # caller-derived rungs are #716's deliberate silent answer, and they mirror steps 1 and 2, so the stop binds
      # them too: the caller's own `Plug::TOP` is found before its superclass's published `Base::TOP`.
      files = {
        "a.rb" => "class Base\n  TOP = 5\nend\n",
        "c.rb" => "class Plug < Base\n  TOP = { n: 1 }\nend\n",
        "b.rb" => "def read_top = TOP\nclass Plug < Base\n  Rigor.dump_type(read_top)\nend\n"
      }
      expect(dumps(files)).to eq(["Dynamic[top]"])
    end

    it "keeps a top-level body's caller-derived rung where nothing writes the top-level name" do
      # Ruby raises `NameError`; the caller's `Plug::TOP` is #716's deliberate silent answer, and it stays.
      files = {
        "a.rb" => "module Plug\n  TOP = 5\nend\n",
        "b.rb" => "def read_top = TOP\nmodule Plug\n  Rigor.dump_type(read_top)\nend\n"
      }
      expect(dumps(files)).to eq(["5"])
    end

    it "stops a path's segment walk at the owner's own write before its superclass's" do
      # Runtime: `{ n: 1 }` both times — `Klass::B` is found in `Klass` before `Base`.
      files = {
        "a.rb" => "class Base\n  B = 5\nend\nclass Klass < Base; end\n",
        "c.rb" => "class Klass\n  B = { n: 1 }\nend\n",
        "b.rb" => "Rigor.dump_type(Klass::B)\nmodule Wrap\n  Rigor.dump_type(Klass::B)\nend\n"
      }
      expect(dumps(files)).to eq(["Dynamic[top]", "Dynamic[top]"])
    end

    it "keeps the segment walk's inherited answer when the owner writes nothing" do
      # Runtime: `5` — `Klass` inherits `B` from `Base`.
      files = {
        "a.rb" => "class Base\n  B = 5\nend\nclass Klass < Base; end\n",
        "b.rb" => "module Wrap\n  Rigor.dump_type(Klass::B)\nend\n"
      }
      expect(dumps(files)).to eq(["5"])
    end

    it "stops at the reading file's own write that its typed table does not carry" do
      # Runtime: `{ n: 1 }`. The census sees a multiple assignment; the per-file table holds plain writes only.
      files = top_limit.merge("b.rb" => "module App\n  LIMIT, OTHER = { n: 1 }, 2\n  Rigor.dump_type(LIMIT)\nend\n")
      expect(dumps(files)).to eq(["Dynamic[top]"])
    end

    it "lets an RBS declaration of the written name answer ahead of the stop" do
      files = top_limit.merge(app_limit, "b.rb" => "module App\n  Rigor.dump_type(LIMIT)\nend\n")
      expect(dumps(files, "module App\n  LIMIT: Hash[Symbol, Integer]\nend\n")).to eq(["Hash[Symbol, Integer]"])
    end

    it "does not stop at a memo, however many files memoize the name" do
      # Runtime: `5`. `LIMIT ||= …` inside `App` finds the top-level `LIMIT`, so it never creates `App::LIMIT`,
      # and `Other`'s memo is no different. Two files' memos bind a compound write's own reading (#617), which is
      # a different question: here the lower rung that answers is exactly what each memo finds.
      files = top_limit.merge(
        "c.rb" => "module App\n  def self.limit = (LIMIT ||= { n: 1 })\nend\n",
        "d.rb" => "module Other\n  def self.limit = (LIMIT ||= { n: 2 })\nend\n",
        "b.rb" => "module App\n  Rigor.dump_type(LIMIT)\nend\n"
      )
      expect(dumps(files)).to eq(["5"])
    end

    it "keeps a rooted read at the top level" do
      # Runtime: `5`. `::LIMIT` names the top-level constant whatever `App` writes.
      expect(dumps(top_limit.merge(app_limit, "b.rb" => "module App\n  Rigor.dump_type(::LIMIT)\nend\n")))
        .to eq(["5"])
    end

    it "reads a compound write's binding off the written candidate" do
      # Runtime: `{ n: 1 }` — `App::LIMIT` is set, so the `||=` keeps it. Before #1290 the plain read resolved
      # the top-level `5`, and #617's gradual binding never ran.
      expect(dumps(top_limit.merge(app_limit, "b.rb" => "module App\n  Rigor.dump_type(LIMIT ||= 1)\nend\n")))
        .to eq(["1 | Dynamic[top]"])
    end
  end

  # Issue #617's compound-write rule reads a constant's current binding off the plain-read ladder. A constant
  # another file writes has none there: an unpublishable value (a Hash) never publishes, and a publishable one
  # is withdrawn by the compound write itself, which the census counts as a second writer. Read as unbound,
  # the write took the memoization idiom's rvalue for a value Ruby stores only when the other file has not
  # loaded yet. Its binding is gradual instead. Each positive is paired with a control whose name nothing
  # but a memo `||=` writes, or nothing the write resolves to, where the ADR-5 memo reading stays.
  describe "a compound write to a constant another file writes" do
    def error_rules(files)
      analysed(files, nil) do |result|
        result.diagnostics.reject { |d| d.severity == :info }.map(&:qualified_rule)
      end
    end

    it "reads an unpublishable foreign write's binding as gradual" do
      # Runtime: `{ x: 1 }` once a.rb has loaded, `0` before.
      expect(dumps("a.rb" => "H2 = { x: 1 }\n",
                   "b.rb" => "w = (H2 ||= 0)\nRigor.dump_type(w)\n")).to eq(["0 | Dynamic[top]"])
    end

    it "does not report a call on the value that `||=` returns" do
      expect(call_rules("a.rb" => "H2 = { x: 1 }\n", "b.rb" => "w = (H2 ||= 0)\nw[:x]\n")).to eq([])
    end

    it "reads a publishable foreign write that the `||=` withdrew as gradual too" do
      # Runtime: `5` once a.rb has loaded, `"s"` before.
      expect(dumps("a.rb" => "N2 = 5\n",
                   "b.rb" => "Rigor.dump_type(N2 ||= \"s\")\n")).to eq([%("s" | Dynamic[top])])
    end

    it "reads `&&=` over a foreign write as gradual" do
      # Runtime: `:off` once a.rb has loaded; NameError before.
      expect(dumps("a.rb" => "FLAG = { on: true }\n",
                   "b.rb" => "Rigor.dump_type(FLAG &&= :off)\n")).to eq([":off | Dynamic[top]"])
    end

    it "resolves the foreign binding through the lexical nesting a plain read takes" do
      files = {
        "a.rb" => "module App\n  LIMIT = { n: 1 }\nend\n",
        "b.rb" => "module App\n  Rigor.dump_type(LIMIT ||= 1)\nend\nRigor.dump_type(App::LIMIT ||= 2)\n"
      }
      expect(dumps(files)).to eq(["1 | Dynamic[top]", "2 | Dynamic[top]"])
    end

    it "reads a foreign write whose base nothing names as gradual" do
      # `k::SLOT = 1` may write the top-level `SLOT` (`k` may be `Object`), as the conflict rule reads it.
      expect(dumps("a.rb" => "[Object].each { |k| k::SLOT = 1 }\n",
                   "b.rb" => "Rigor.dump_type(SLOT ||= \"s\")\n")).to eq([%("s" | Dynamic[top])])
    end

    it "reads that wildcard as gradual where no census name the ladder reaches shares its segment" do
      # A `class << self` write is censused under no name, so only the wildcard key carries `REG`.
      files = {
        "a.rb" => "class Foo; end\n[Foo].each { |k| k::REG = { x: 1 } }\n",
        "b.rb" => "class Foo\n  class << self\n    def r = Rigor.dump_type(REG ||= 0)\n  end\nend\n"
      }
      expect(dumps(files)).to eq(["0 | Dynamic[top]"])
    end

    it "reads a foreign write through a `self::` or dynamic base as gradual" do
      # Runtime: `{ x: 1 }` for both once a.rb has loaded.
      files = {
        "a.rb" => "class Foo\n  H2 = { x: 1 }\nend\n",
        "b.rb" => "class Foo\n  Rigor.dump_type(self::H2 ||= 0)\nend\n" \
                  "def put(klass) = Rigor.dump_type(klass::H2 ||= 1)\n"
      }
      expect(dumps(files)).to eq(["0 | Dynamic[top]", "1 | Dynamic[top]"])
    end

    it "reads a foreign path write the census keeps as written" do
      # The census spells `Foo::BAR = …` inside `module M` as `Foo::BAR` (#690), a name the ladder never tries.
      files = {
        "a.rb" => "module M\n  module Foo; end\n  Foo::BAR = { x: 1 }\nend\n",
        "b.rb" => "Rigor.dump_type(M::Foo::BAR ||= 0)\n"
      }
      expect(dumps(files)).to eq(["0 | Dynamic[top]"])
    end

    it "keeps the memo reading for a name the ladder cannot reach from the write" do
      # Runtime: `{}`. `Other::REGISTRY` is not the top-level `REGISTRY` the memo writes.
      files = {
        "a.rb" => "module Other\n  REGISTRY = []\nend\n",
        "b.rb" => "def registry = Rigor.dump_type(REGISTRY ||= {})\n"
      }
      expect(dumps(files)).to eq(["{}"])
    end

    it "keeps a top-level memo off a foreign constant of the namespace that calls it" do
      # Runtime: `{}`. The caller's `Plugin::REGISTRY` is written in a.rb, but Ruby resolves the top-level
      # `def`'s `REGISTRY` at the top level, where only the memo writes it.
      files = {
        "a.rb" => "class Plugin\n  REGISTRY = \"plugins\"\nend\n",
        "b.rb" => "def registry = (REGISTRY ||= {})\n\nclass Plugin\n  def entries = Rigor.dump_type(registry)\nend\n"
      }
      expect(dumps(files)).to eq(["{}"])
    end

    it "keeps a rooted memo off a nearer foreign constant" do
      # Runtime: `0`. `::ROOT` is the top-level constant, which nothing but the memo writes.
      files = {
        "a.rb" => "module Mod\n  ROOT = { a: 1 }\nend\n",
        "b.rb" => "module Mod\n  Rigor.dump_type(::ROOT ||= 0)\nend\n"
      }
      expect(dumps(files)).to eq(["0"])
    end

    it "keeps the memo reading beside another memo of the name in the same file" do
      files = {
        "a.rb" => "UNRELATED = { x: 1 }\n",
        "b.rb" => "def registry = Rigor.dump_type(REGISTRY ||= {})\ndef again = (REGISTRY ||= {})\n"
      }
      expect(dumps(files)).to eq(["{}"])
    end

    it "counts one file's memo once however discovery spells the file" do
      # Checking `<dir>/./lib` against a configured `<dir>/lib` widens discovery over both spellings, so the
      # census holds the one memo under two paths.
      Dir.mktmpdir do |dir|
        lib = File.join(dir, "lib")
        FileUtils.mkdir_p(lib)
        File.write(File.join(lib, "b.rb"), "def registry = Rigor.dump_type(REGISTRY ||= {})\n")
        runner = Rigor::Analysis::Runner.new(
          configuration: Rigor::Configuration.new("paths" => [lib]), cache_store: nil
        )
        result = guarded_run(runner, [File.join(dir, ".", "lib")])
        dumped = result.diagnostics.select { |d| d.qualified_rule == "dump.type" }.map(&:message)
        expect(dumped).to eq(["dump_type: {}"])
      end
    end

    it "reads a memo another file shares as gradual" do
      # Runtime: `{ x: 1 }` once a.rb has loaded — a.rb's `||=` sets the constant b.rb's then reads.
      expect(dumps("a.rb" => "H3 ||= { x: 1 }\n",
                   "b.rb" => "Rigor.dump_type(H3 ||= 0)\n")).to eq(["0 | Dynamic[top]"])
    end

    it "does not report a call on a value another file's memo set" do
      # Runtime: `6` once a.rb has loaded.
      files = {
        "a.rb" => "DEFAULTS ||= { timeout: 5 }\n",
        "b.rb" => "d = (DEFAULTS ||= {})\nd[:timeout] + 1\n"
      }
      expect(error_rules(files)).to eq([])
    end

    it "reads another file's memo of the segment as gradual through the lexical nesting" do
      # Runtime: `{ n: 1 }` once a.rb has loaded — `LIM` inside `App` finds the top-level constant.
      expect(dumps("a.rb" => "LIM ||= { n: 1 }\n",
                   "b.rb" => "module App\n  Rigor.dump_type(LIM ||= 0)\nend\n")).to eq(["0 | Dynamic[top]"])
    end

    it "keeps the memo reading at a call site in another file" do
      # Runtime: `{}` at both calls. The callee body is typed with the caller's scope, so the memo's own write
      # must not look like another file's.
      files = {
        "c.rb" => "class Reg\n  def self.all = (REGISTRY ||= {})\n  Rigor.dump_type(all)\nend\n",
        "b.rb" => "Rigor.dump_type(Reg.all)\n"
      }
      expect(dumps(files)).to eq(["{}", "{}"])
    end
  end
end
