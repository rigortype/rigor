# frozen_string_literal: true

require "spec_helper"
require "timeout"
require "tmpdir"
require "fileutils"

RSpec.describe Rigor::Environment::RbsLoader do
  let(:loader) { described_class.default }

  describe ".default" do
    it "memoizes a single shared instance" do
      expect(described_class.default).to equal(described_class.default)
    end

    it "returns a frozen loader" do
      expect(described_class.default).to be_frozen
    end

    it "loads core only (no opt-in libraries or signature paths)" do
      expect(described_class.default.libraries).to be_empty
      expect(described_class.default.signature_paths).to be_empty
    end
  end

  describe ".vendored_gem_names" do
    it "returns the gem subdirectory names under data/vendored_gem_sigs/" do
      names = described_class.vendored_gem_names
      # The set is the source of truth for RbsCollectionDiscovery's skip list; assert the known native-ext /
      # Rails-ubiquitous gems that drove the collision fix are present.
      expect(names).to include("redis", "nokogiri", "pg", "bcrypt", "cgi")
    end

    it "excludes the non-gem README.md sibling file" do
      expect(described_class.vendored_gem_names).not_to include("README.md")
    end
  end

  describe ".gem_overlay_sig_paths" do
    it "returns the bundled overlay directory for a gem that ships one" do
      paths = described_class.gem_overlay_sig_paths(["activesupport"])
      expect(paths.size).to eq(1)
      expect(paths.first).to be_a(Pathname)
      expect(paths.first.to_s).to end_with("data/gem_overlay/activesupport")
      expect(paths.first.join("core_ext.rbs")).to be_file
    end

    it "ignores gems with no bundled overlay" do
      expect(described_class.gem_overlay_sig_paths(%w[rake no_such_gem])).to be_empty
    end

    it "returns paths only for the gems that have an overlay, in input order" do
      paths = described_class.gem_overlay_sig_paths(%w[rake activesupport])
      expect(paths.map { |p| p.basename.to_s }).to eq(["activesupport"])
    end
  end

  # Issue #632/#660 — `ReceiverPredicates.gem_overlay_loaded?` calls this instead of reaching for
  # `GEM_OVERLAY_SIGS_ROOT` directly: that constant is defined inside this class's `class << self` block, so
  # it is reachable from methods in the SAME block but not as `RbsLoader::GEM_OVERLAY_SIGS_ROOT` from outside
  # (a `NameError` a plain constant reference doesn't catch — this method is the public seam instead).
  describe ".under_gem_overlay_root?" do
    it "is true for a path this method's own gem_overlay_sig_paths would return" do
      path = described_class.gem_overlay_sig_paths(["activesupport"]).first
      expect(described_class.under_gem_overlay_root?(path)).to be(true)
    end

    it "is true for a String path under the root, not only a Pathname" do
      dir = described_class.gem_overlay_sig_paths(["activesupport"]).first
      expect(described_class.under_gem_overlay_root?("#{dir}/core_ext.rbs")).to be(true)
    end

    it "is false for a path outside the gem-overlay root" do
      expect(described_class.under_gem_overlay_root?("/some/project/sig")).to be(false)
    end

    it "is false for a differently-named sibling directory that merely shares the prefix" do
      root = described_class.gem_overlay_sig_paths(["activesupport"]).first.dirname
      expect(described_class.under_gem_overlay_root?("#{root}_other/activesupport")).to be(false)
    end
  end

  describe "with stdlib library opt-in" do
    let(:custom_loader) { described_class.new(libraries: ["pathname"]) }

    it "loads the requested stdlib classes" do
      expect(custom_loader.class_known?("Pathname")).to be(true)
    end

    it "tolerates unknown library names by failing soft" do
      bad_loader = described_class.new(libraries: ["this_library_does_not_exist_xyz"])
      expect(bad_loader.class_known?("Integer")).to be(true)
    end
  end

  # Issue #1109 — the `rbs` gem's `sig/shims/enumerable.rbs` prepends `(2) -> Enumerator[[Elem, Elem], void]`
  # to `Enumerable#each_slice`, which CRuby contradicts (`[1, 2, 3].each_slice(2).to_a == [[1, 2], [3]]`).
  describe "with the rbs library loaded" do
    let(:rbs_library_loader) { described_class.new(libraries: ["rbs"]) }

    it "drops the rbs gem's unsound Enumerable#each_slice shim overloads" do
      method = rbs_library_loader.instance_method(class_name: "Array", method_name: :each_slice)
      signatures = method.method_types.map(&:to_s)
      # The type-parameter name differs across rbs lines (`E` on 4.x, `Elem` on 3.x).
      expect(signatures)
        .to include(a_string_matching(/\A\(::(?:Integer|int) n\) -> ::Enumerator\[::Array\[\w+\], self\]\z/))
      expect(signatures.grep(/\A\(2\)/)).to be_empty
    end

    it "keeps the rbs gem's own declarations" do
      expect(rbs_library_loader.class_known?("RBS::Environment")).to be(true)
    end
  end

  describe "with project signature paths" do
    let(:project_loader) do
      described_class.new(
        signature_paths: [Pathname(__dir__).join("../../../sig").expand_path]
      )
    end

    it "loads classes declared in the project's sig/ tree" do
      expect(project_loader.class_known?("Rigor::Configuration")).to be(true)
      expect(project_loader.class_known?("Rigor::Analysis::Diagnostic")).to be(true)
    end

    it "silently ignores non-existent signature directories" do
      empty_loader = described_class.new(signature_paths: ["/path/that/definitely/does/not/exist"])
      expect(empty_loader.class_known?("Integer")).to be(true)
      expect(empty_loader.class_known?("Rigor::Configuration")).to be(false)
    end
  end

  describe "class-alias resolution (`class Mutex = Thread::Mutex`)" do
    # An RBS class alias lives only in `class_alias_decls`, so `class_known?` reports it but the definition builder
    # (which only knows `class_decls`) could not enumerate its methods. The loader now normalises the alias to its
    # canonical target before building, so dispatch and the `call.undefined-method` existence check both work on
    # `Mutex`.
    it "reports the alias as known" do
      expect(loader.class_known?("Mutex")).to be(true)
    end

    it "builds the instance definition by resolving the alias target" do
      expect(loader.instance_definition("Mutex")).not_to be_nil
      expect(loader.instance_method_names("Mutex")).to include(:synchronize, :lock, :unlock)
    end

    it "resolves an instance method through the alias" do
      expect(loader.instance_method(class_name: "Mutex", method_name: :synchronize)).not_to be_nil
    end

    it "resolves the singleton (class-side) definition through the alias" do
      expect(loader.singleton_method(class_name: "Mutex", method_name: :new)).not_to be_nil
    end

    it "leaves a non-alias class unchanged" do
      expect(loader.instance_method_names("Integer")).to include(:+, :to_s)
    end
  end

  describe "#class_known?" do
    it "is true for core classes (Integer, String, Array)" do
      expect(loader.class_known?("Integer")).to be(true)
      expect(loader.class_known?("String")).to be(true)
      expect(loader.class_known?("Array")).to be(true)
    end

    it "accepts both unprefixed and absolute names" do
      expect(loader.class_known?("Integer")).to be(true)
      expect(loader.class_known?("::Integer")).to be(true)
    end

    it "is true for nested core classes" do
      expect(loader.class_known?("Encoding::Converter")).to be(true)
    end

    it "is true for core modules (Comparable, Math)" do
      expect(loader.class_known?("Comparable")).to be(true)
      expect(loader.class_known?("Math")).to be(true)
    end

    it "is false for unknown names" do
      expect(loader.class_known?("ThisClassDoesNotExist123")).to be(false)
    end

    it "tolerates malformed names without raising" do
      expect(loader.class_known?("not a name")).to be(false)
      expect(loader.class_known?("")).to be(false)
    end
  end

  describe "#rbs_module?" do
    it "is true for core modules (Comparable, Enumerable, Kernel)" do
      expect(loader.rbs_module?("Comparable")).to be(true)
      expect(loader.rbs_module?("Enumerable")).to be(true)
      expect(loader.rbs_module?("Kernel")).to be(true)
    end

    it "is false for core classes (Object, Integer, String)" do
      expect(loader.rbs_module?("Object")).to be(false)
      expect(loader.rbs_module?("Integer")).to be(false)
      expect(loader.rbs_module?("String")).to be(false)
    end

    it "is false for unknown names" do
      expect(loader.rbs_module?("ThisModuleDoesNotExist123")).to be(false)
    end

    it "accepts both unprefixed and absolute names" do
      expect(loader.rbs_module?("Kernel")).to be(true)
      expect(loader.rbs_module?("::Kernel")).to be(true)
    end

    it "tolerates malformed names without raising" do
      expect(loader.rbs_module?("not a name")).to be(false)
      expect(loader.rbs_module?("")).to be(false)
    end
  end

  describe "#instance_method" do
    it "returns the method definition for a known instance method" do
      method = loader.instance_method(class_name: "Integer", method_name: :succ)
      expect(method).to be_a(RBS::Definition::Method)
      expect(method.method_types).not_to be_empty
    end

    it "resolves inherited methods (Integer < Numeric < Comparable < Object)" do
      method = loader.instance_method(class_name: "Integer", method_name: :tap)
      expect(method).not_to be_nil
    end

    it "returns nil for unknown methods" do
      method = loader.instance_method(class_name: "Integer", method_name: :totally_does_not_exist)
      expect(method).to be_nil
    end

    it "returns nil for unknown classes" do
      method = loader.instance_method(class_name: "ThisClassDoesNotExist123", method_name: :succ)
      expect(method).to be_nil
    end
  end

  describe "capability-role catalog (data/capability_roles/)" do
    # Issue #928 — the consumer (`%a{rigor:v1:conforms-to _ClosableStream}`) shipped before the catalog did,
    # so a directive written by following the specification asserted nothing at all.
    let(:env) { described_class.build_env_for(libraries: [], signature_paths: []) }

    it "exposes a non-empty catalog sig path set" do
      expect(described_class.capability_role_sig_paths).not_to be_empty
      expect(described_class.capability_role_sig_paths).to all(be_a(Pathname))
    end

    it "declares every role ADR-1 names, plus the specification's `_Closable` running example" do
      names = env.interface_decls.keys.map(&:to_s)
      expect(names).to include(
        "::_Closable", "::_RewindableStream", "::_ClosableStream", "::_FileDescriptorBacked", "::_Callable"
      )
    end

    it "declares exactly the members the specification's table lists for each role" do
      members = lambda do |name|
        entry = env.interface_decls.fetch(RBS::TypeName.parse(name))
        entry.decl.members.grep(RBS::AST::Members::MethodDefinition).map { |m| m.name.to_s }.sort
      end

      expect(members.call("::_RewindableStream")).to eq(%w[read rewind])
      expect(members.call("::_ClosableStream")).to eq(%w[close closed?])
      expect(members.call("::_FileDescriptorBacked")).to eq(%w[fileno])
      expect(members.call("::_Callable")).to eq(%w[call])
      expect(members.call("::_Closable")).to eq(%w[close])
    end

    it "is not generic — `_Callable[**A, R]` is not RBS grammar, so the shipped role takes no parameters" do
      entry = env.interface_decls.fetch(RBS::TypeName.parse("::_Callable"))
      expect(entry.decl.type_params).to be_empty
    end

    context "when the project declares an interface of the same name" do
      # The catalog is added per DECLARATION, after the project's own signatures, so a project that already
      # owns `_Closable` keeps its own — and keeps the four roles it did not declare. Every other bundled
      # source is what `from_loader` builds the env FROM, so a colliding project file is quarantined there
      # instead; a top-level name as ordinary as `_Closable` must not cost a project its whole `sig/` file.
      let(:sig_dir) { Pathname(Dir.mktmpdir) }
      let(:env) { described_class.build_env_for(libraries: [], signature_paths: [sig_dir]) }

      before do
        File.write(sig_dir.join("roles.rbs"), <<~RBS)
          interface _Closable
            def close: () -> untyped
            def flush: () -> untyped
          end
        RBS
      end

      after { FileUtils.remove_entry(sig_dir) }

      it "keeps the project's own declaration" do
        entry = env.interface_decls.fetch(RBS::TypeName.parse("::_Closable"))
        names = entry.decl.members.grep(RBS::AST::Members::MethodDefinition).map { |m| m.name.to_s }.sort
        expect(names).to eq(%w[close flush])
      end

      it "still ships the roles the project did not declare" do
        expect(env.interface_decls.keys.map(&:to_s)).to include("::_ClosableStream", "::_Callable")
      end

      # Issue #3472 — under `rigor mcp`'s regular-files restriction a FIFO named `*.rbs` inside a
      # signature directory is refused at enumeration instead of blocking the per-file read.
      it "refuses a non-regular signature file inside the regular-files restriction" do
        fifo = sig_dir.join("held.rbs")
        File.mkfifo(fifo)

        message = Timeout.timeout(10) do
          Rigor::Configuration::Loader.regular_files_only do
            described_class.build_env_for(libraries: [], signature_paths: [sig_dir])
            nil
          rescue Rigor::ConfigurationError => e
            e.message
          end
        end
        expect(message).to eq("signature path is not a regular file: #{fifo} (rigor mcp reads only regular files)")
      end

      # Issue #3472 (review) — entries the CLI quarantine skips (a dangling symlink, a directory named
      # `*.rbs`) stay skipped under the restriction: only a read that could block is refused, never a
      # whole-call internal error.
      it "still builds under the restriction with a dangling symlink and a directory named *.rbs" do
        File.symlink("missing-target.rbs", sig_dir.join("dangle.rbs"))
        FileUtils.mkdir_p(sig_dir.join("sub.rbs"))

        built = Rigor::Configuration::Loader.regular_files_only do
          described_class.build_env_for(libraries: [], signature_paths: [sig_dir])
        end
        expect(built).to be_a(RBS::Environment)
      end
    end
  end

  describe "core overlay (data/core_overlay/)" do
    # `Numeric#to_f`/`to_i`/`to_r` are not declared on the abstract `Numeric` by upstream `ruby/rbs` (only on the
    # concrete subclasses), but Rigor widens arithmetic chains to `Numeric`, so the overlay reopens the class to supply
    # them. See data/core_overlay/numeric.rbs.
    it "exposes a non-empty overlay sig path set" do
      expect(described_class.core_overlay_sig_paths).not_to be_empty
      expect(described_class.core_overlay_sig_paths).to all(be_a(Pathname))
    end

    it "resolves Numeric#to_f / #to_i / #to_r added by the overlay" do
      %i[to_f to_i to_r].each do |name|
        method = loader.instance_method(class_name: "Numeric", method_name: name)
        expect(method).not_to be_nil, "expected overlay to declare Numeric##{name}"
        expect(method.method_types).not_to be_empty
      end
    end

    it "leaves the upstream Numeric#to_c / #to_int declarations intact" do
      %i[to_c to_int].each do |name|
        expect(loader.instance_method(class_name: "Numeric", method_name: name)).not_to be_nil
      end
    end

    # `Pathname#expand_path` delegates to `File.expand_path` at runtime, which accepts any `to_path`-bearing object as
    # its `dir` base. The upstream RBS sig only allows `String`, causing false positives when a `Pathname` is passed as
    # the base (the Bundler pattern). See data/core_overlay/pathname.rbs.
    context "with the pathname stdlib library loaded" do
      # Pathname is a stdlib library (not core), so we need a loader that opts in to it.
      let(:pathname_loader) { described_class.new(libraries: ["pathname"]) }

      it "resolves Pathname#expand_path with the widened overlay signature" do
        method = pathname_loader.instance_method(class_name: "Pathname", method_name: :expand_path)
        expect(method).not_to be_nil, "expected overlay to declare Pathname#expand_path"
        expect(method.method_types).not_to be_empty
        # The overlay widens the optional `dir` parameter to accept Pathname in addition to String; verify at least one
        # overload carries a parameter.
        param_types = method.method_types.flat_map { |mt| mt.type.required_positionals + mt.type.optional_positionals }
        expect(param_types).not_to be_empty
      end

      it "leaves the upstream Pathname#expand_path return type as Pathname" do
        method = pathname_loader.instance_method(class_name: "Pathname", method_name: :expand_path)
        return_types = method.method_types.map { |mt| mt.type.return_type.to_s }
        expect(return_types).to all(eq("::Pathname"))
      end
    end

    # Issue #1121 — CRuby redefines most of `Enumerable` on `Enumerator::Lazy` so the call chains another
    # lazy enumerator, but upstream `ruby/rbs` declares none of them on the class: dispatch walked up to
    # `Enumerable` and adopted its EAGER return type, losing the receiver class and reporting
    # `call.undefined-method` for the terminal `force` / `eager` on correct code. See
    # data/core_overlay/enumerator.rbs.
    it "resolves the lazy-chaining methods the overlay reopens on Enumerator::Lazy" do
      %i[
        map collect select filter find_all reject filter_map flat_map collect_concat
        take take_while drop drop_while uniq grep grep_v
      ].each do |name|
        method = loader.instance_method(class_name: "Enumerator::Lazy", method_name: name)
        expect(method).not_to be_nil, "expected the overlay to declare Enumerator::Lazy##{name}"
        # The declaration must be ON the class, not the `Enumerable` one it replaces: an inherited answer
        # is the eager `Array[U]` this overlay exists to override.
        expect(method.defs.map { |definition| definition.defined_in.to_s }.uniq).to eq(["::Enumerator::Lazy"]),
                                                                                    "Enumerator::Lazy##{name}"
      end
    end

    # A second declaration of a method `rbs` core already declares on this class is a
    # `DuplicatedMethodDefinitionError`, which degrades the whole class to `Dynamic[top]`. `eager` is
    # deliberately NOT in this list: core declares it only on the 4.x rbs line, and a `| ...` overload
    # continuation with no base declaration raises `InvalidOverloadMethodError` on 3.10 — the failure mode
    # that costs the whole class. Both the pinned 4.x line and the compat matrix's 3.10 leg declare
    # `compact` and `force`.
    it "leaves the upstream Enumerator::Lazy declarations to rbs core" do
      %i[compact force].each do |name|
        expect(loader.instance_method(class_name: "Enumerator::Lazy", method_name: name)).not_to be_nil
      end
    end

    # `Psych.parse` (= `YAML.parse`) and the two-arg `CSV::MalformedCSVError.new(message, line)` are real
    # stdlib API the pinned `rbs` gem omits; the overlay restores them so GitLab's `YAML.parse(...)` and
    # `raise CSV::MalformedCSVError.new(msg, line)` don't false-fire undefined-method / wrong-arity. See
    # data/core_overlay/psych.rbs + csv.rbs.
    context "with the psych / csv stdlib libraries loaded" do
      let(:stdlib_loader) { described_class.new(libraries: %w[psych csv]) }

      it "resolves the singleton `Psych.parse` added by the overlay" do
        method = stdlib_loader.singleton_definition("Psych")&.methods&.[](:parse)
        expect(method).not_to be_nil, "expected overlay to declare Psych.parse"
        expect(method.method_types).not_to be_empty
      end

      it "resolves the two-arg `CSV::MalformedCSVError#initialize` added by the overlay" do
        method = stdlib_loader.instance_method(class_name: "CSV::MalformedCSVError", method_name: :initialize)
        expect(method).not_to be_nil, "expected overlay to declare CSV::MalformedCSVError#initialize"
        # A `(String, ?Integer)` overload — at least one positional beyond the inherited single-arg form.
        positionals = method.method_types.flat_map { |mt| mt.type.required_positionals + mt.type.optional_positionals }
        expect(positionals.size).to be >= 2
      end
    end
  end

  describe "#instance_definition" do
    it "memoizes per-class definitions" do
      first = loader.instance_definition("Integer")
      second = loader.instance_definition("Integer")
      expect(first).to equal(second)
    end

    it "returns nil for unknown classes" do
      expect(loader.instance_definition("ThisClassDoesNotExist123")).to be_nil
    end
  end

  describe "#singleton_method (Slice 4 phase 2b)" do
    it "returns class methods declared on the class itself (Integer.sqrt)" do
      method = loader.singleton_method(class_name: "Integer", method_name: :sqrt)
      expect(method).to be_a(RBS::Definition::Method)
      expect(method.method_types).not_to be_empty
    end

    it "returns inherited class methods (Foo.new from Class#new)" do
      method = loader.singleton_method(class_name: "Integer", method_name: :new)
      expect(method).not_to be_nil
    end

    it "returns inherited class methods from Module (Foo.name)" do
      method = loader.singleton_method(class_name: "Integer", method_name: :name)
      expect(method).not_to be_nil
    end

    it "is namespace-disjoint from #instance_method" do
      # Module#instance_methods is a singleton-side method on every class type; it MUST NOT be exposed on the instance
      # side.
      expect(loader.instance_method(class_name: "Integer", method_name: :instance_methods)).to be_nil
      expect(loader.singleton_method(class_name: "Integer", method_name: :instance_methods)).not_to be_nil
    end

    it "returns nil for unknown methods" do
      expect(loader.singleton_method(class_name: "Integer", method_name: :totally_does_not_exist)).to be_nil
    end

    it "returns nil for unknown classes" do
      expect(loader.singleton_method(class_name: "ThisClassDoesNotExist123", method_name: :new)).to be_nil
    end
  end

  describe "#singleton_definition (Slice 4 phase 2b)" do
    it "memoizes per-class definitions" do
      first = loader.singleton_definition("Integer")
      second = loader.singleton_definition("Integer")
      expect(first).to equal(second)
    end

    it "is distinct from instance_definition for the same class" do
      inst = loader.instance_definition("Integer")
      sing = loader.singleton_definition("Integer")
      expect(inst).not_to equal(sing)
    end

    it "returns nil for unknown classes" do
      expect(loader.singleton_definition("ThisClassDoesNotExist123")).to be_nil
    end
  end

  describe "definition build failure warning (#295)" do
    # A `signature_paths:` file that PARSES cleanly — so `#env` builds successfully and `class_known?`
    # comes back true — but whose class declares the same method twice without an overload marker. RBS
    # only detects that when `RBS::DefinitionBuilder` actually builds the definition, which (unlike the
    # env-build failures exercised above) happens LAZILY: per class, on the first caller that asks. This is
    # exactly the shape the loader's memoised-nil rescue used to swallow in silence — the class stayed
    # "known", so every subsequent call to it, real methods and typos alike, degraded to `Dynamic[top]`
    # unwitnessed.
    let(:tmpdir) { Dir.mktmpdir("rigor-rbs-loader-definition-build-spec-") }

    after { FileUtils.rm_rf(tmpdir) }

    def write_duplicate_method_rbs(tmpdir)
      File.write(
        File.join(tmpdir, "widget.rbs"),
        "class Widget\n  def bar: () -> void\n  def bar: () -> String\nend\n"
      )
    end

    it "warns once, naming the class and the colliding declaration file" do
      write_duplicate_method_rbs(tmpdir)
      loader = described_class.new(signature_paths: [tmpdir])
      messages = []
      allow(loader).to receive(:warn) { |msg| messages << msg }

      expect(loader.instance_definition("Widget")).to be_nil
      expect(messages.size).to eq(1)
      expect(messages.first).to include("RBS definition build failed")
      expect(messages.first).to include("Widget")
      expect(messages.first).to include("DuplicatedMethodDefinitionError")
      expect(messages.first).to include(File.join(tmpdir, "widget.rbs"))
    end

    it "does not double-warn when both the instance and singleton sides fail for the same class" do
      write_duplicate_method_rbs(tmpdir)
      loader = described_class.new(signature_paths: [tmpdir])
      messages = []
      allow(loader).to receive(:warn) { |msg| messages << msg }

      loader.instance_definition("Widget")
      loader.singleton_definition("Widget")
      loader.instance_definition("Widget") # per-process memo cache hit — must not re-warn

      expect(messages.size).to eq(1)
    end

    it "collapses internal-demand banners across episodes in one loader process" do
      File.write(
        File.join(tmpdir, "widgets.rbs"),
        "class Widget\n  def bar: () -> void\n  def bar: () -> String\nend\n\n" \
        "class Gadget\n  def baz: () -> void\n  def baz: () -> String\nend\n"
      )
      loader = described_class.new(signature_paths: [tmpdir])
      messages = []
      allow(loader).to receive(:warn) { |msg| messages << msg }

      loader.send(:during_internal_demand) { loader.instance_definition("Widget") }
      loader.send(:during_internal_demand) { loader.instance_definition("Gadget") }

      expect(messages.size).to eq(1)
      expect(messages.first).to include("Internal whole-universe demand found")
    end

    it "keeps the fallback banner when an internal demand aborts before aggregation" do
      write_duplicate_method_rbs(tmpdir)
      cache_store = Rigor::Cache::Store.new(root: File.join(tmpdir, ".rigor", "cache"))
      loader = described_class.new(signature_paths: [tmpdir], cache_store: cache_store)
      messages = []
      allow(loader).to receive(:warn) { |msg| messages << msg }
      allow(loader).to receive(:singleton_definitions_table).and_raise("aggregation unavailable")

      expect { loader.prewarm }.to raise_error(RuntimeError, "aggregation unavailable")
      expect(messages.size).to eq(1)
      expect(messages.first).to include("RBS definition build failed")
      expect(messages.first).to include("Widget")
    end

    it "keeps an abort-time fallback banner after an earlier internal-demand summary" do
      write_duplicate_method_rbs(tmpdir)
      File.write(
        File.join(tmpdir, "gadget.rbs"),
        "class Gadget\n  def baz: () -> void\n  def baz: () -> String\nend\n"
      )
      cache_store = Rigor::Cache::Store.new(root: File.join(tmpdir, ".rigor", "cache"))
      loader = described_class.new(signature_paths: [tmpdir], cache_store: cache_store)
      messages = []
      allow(loader).to receive(:warn) { |msg| messages << msg }
      allow(loader).to receive(:singleton_definitions_table).and_raise("aggregation unavailable")

      loader.send(:during_internal_demand) { loader.instance_definition("Widget") }
      expect(messages.size).to eq(1)
      expect(messages.first).to include("Internal whole-universe demand found")

      expect { loader.prewarm }.to raise_error(RuntimeError, "aggregation unavailable")
      expect(messages.size).to eq(2)
      expect(messages.last).to include("RBS definition build failed")
      expect(messages.last).to include("Gadget")
      expect(messages.last).not_to include("Internal whole-universe demand found")
    end

    it "keeps the class known and fails soft: dispatch degrades without a crash or new diagnostic" do
      write_duplicate_method_rbs(tmpdir)
      loader = described_class.new(signature_paths: [tmpdir])
      allow(loader).to receive(:warn)

      expect(loader.class_known?("Widget")).to be(true)
      expect(loader.instance_definition("Widget")).to be_nil
      expect(loader.instance_method(class_name: "Widget", method_name: :bar)).to be_nil
    end

    it "does not warn for a class whose definition builds cleanly" do
      File.write(File.join(tmpdir, "widget.rbs"), "class Widget\n  def bar: () -> void\nend\n")
      loader = described_class.new(signature_paths: [tmpdir])
      messages = []
      allow(loader).to receive(:warn) { |msg| messages << msg }

      expect(loader.instance_definition("Widget")).not_to be_nil
      expect(messages).to be_empty
    end

    it "warns identically on a cache-hit run (definition builds stay per-process since ADR-54)" do
      write_duplicate_method_rbs(tmpdir)
      cache_store = Rigor::Cache::Store.new(root: File.join(tmpdir, ".rigor", "cache"))

      warm = described_class.new(signature_paths: [tmpdir], cache_store: cache_store)
      allow(warm).to receive(:warn) # populate the env cache; not what this example asserts
      warm.send(:env)

      loader = described_class.new(signature_paths: [tmpdir], cache_store: cache_store)
      messages = []
      allow(loader).to receive(:warn) { |msg| messages << msg }

      expect(loader.instance_definition("Widget")).to be_nil
      expect(messages.size).to eq(1)
      expect(messages.first).to include("RBS definition build failed")
    end

    # Issue #696 — the stderr banner above is not a diagnostic, so it never reached `--format json`, SARIF,
    # CI annotations, the LSP, or the exit code. `#definition_build_failures` is the recorded half the
    # analysis layer turns into `rbs.coverage.definition-build-failed`.
    it "records the failed class, the error class, the message and the colliding file for the diagnostic" do
      write_duplicate_method_rbs(tmpdir)
      loader = described_class.new(signature_paths: [tmpdir])
      allow(loader).to receive(:warn)

      expect(loader.instance_definition("Widget")).to be_nil

      class_name, error_class, member, buffers = loader.definition_build_failures.first
      expect(loader.definition_build_failures.size).to eq(1)
      expect(class_name).to eq("Widget")
      expect(error_class).to eq("RBS::DuplicatedMethodDefinitionError")
      # The MEMBER, off the error object rather than parsed out of its message: the message is built from
      # `RBS::Location`s, which the ADR-54 env cache dumps to a `<cached>` sentinel, so a warm run would
      # otherwise report different text than a cold one (issue #696 review, F4).
      expect(member).to eq("::Widget#bar")
      expect(buffers).to eq([File.join(tmpdir, "widget.rbs")])
    end

    # F4 — a cache hit must report the SAME thing a cold run does, member and file alike.
    #
    # `#qualified_method_name` is a `TypeName` + Symbol, so the member always round-tripped. The FILE did
    # not: the ADR-54 marshal patch reconstructed every `RBS::Location` behind a `<cached>` sentinel, so a
    # warm run named no file and a cold run named one — the same project saying different things by cache
    # state. The patch now keeps `buffer.name`, so both name the file.
    #
    # `eq`, not `not_to include`: the weaker form passes on `[]`, which is exactly the residual it was
    # supposed to document (issue #696 review, second pass, nit 2).
    it "reports the same member AND the same file on a cache-hit run as on a cold one" do
      write_duplicate_method_rbs(tmpdir)
      cache_store = Rigor::Cache::Store.new(root: File.join(tmpdir, ".rigor", "cache"))
      warm = described_class.new(signature_paths: [tmpdir], cache_store: cache_store)
      allow(warm).to receive(:warn)
      warm.send(:env)

      loader = described_class.new(signature_paths: [tmpdir], cache_store: cache_store)
      allow(loader).to receive(:warn)
      loader.instance_definition("Widget")

      _, _, member, buffers = loader.definition_build_failures.first
      expect(member).to eq("::Widget#bar")
      expect(buffers).to eq([File.join(tmpdir, "widget.rbs")])
    end

    # F4, the other half — the sentinel itself, driven straight through the buffer extractor. A warm
    # cross-process run reported `Conflicting signature file(s): <cached>`, naming a sentinel as if it were
    # a path the user could open. It is dropped, so the clause is simply absent rather than wrong.
    it "never reports the marshal sentinel as a conflicting signature file" do
      loader = described_class.new
      buffer = Struct.new(:name).new(described_class::CACHED_LOCATION_BUFFER_NAME)
      member = Struct.new(:location).new(Struct.new(:buffer).new(buffer))
      # `Struct.new(:members)` would override `Struct#members`; a bare object carrying the accessor is what
      # the real `RBS::DuplicatedMethodDefinitionError` looks like to this method anyway.
      error = Object.new
      error.define_singleton_method(:members) { [member] }

      expect(loader.send(:definition_build_conflict_buffers, error)).to eq([])
    end

    # `::Widget` (the eager table walk's `RBS::TypeName#to_s` spelling) and `Widget` (a dispatch site's) are
    # the same class, and a diagnostic that named both would be lying about the count.
    it "records one entry per class however the caller spelled the name" do
      write_duplicate_method_rbs(tmpdir)
      loader = described_class.new(signature_paths: [tmpdir])
      allow(loader).to receive(:warn)

      loader.instance_definition("Widget")
      loader.singleton_definition("::Widget")

      expect(loader.definition_build_failures.map(&:first)).to eq(["Widget"])
    end

    # Issue #1902 — the two sides of one class can fail for DIFFERENT reasons, and which side a run demands
    # first depends on which files it analysed. The recorded tuple is chosen from both sides by a fixed
    # order, so a run that only asks for the instance side and one that only asks for the singleton side
    # report the same failure.
    it "records the same tuple for a two-sided failure whichever side was demanded" do
      File.write(File.join(tmpdir, "berry.rbs"), <<~RBS)
        class Berry
          def self.s: () -> Integer
          def self.s: () -> Integer
          def i: () -> Integer
          def i: () -> Integer
        end
      RBS
      recorded = %i[instance_definition singleton_definition].map do |demand|
        loader = described_class.new(signature_paths: [tmpdir])
        allow(loader).to receive(:warn)
        loader.public_send(demand, "Berry")
        loader.definition_build_failures
      end

      expect(recorded.uniq.size).to eq(1)
      expect(recorded.first.map { |failure| failure[2] }).to eq(["::Berry#i"])
    end

    # The must-still-succeed twin of the two above: a healthy sig set records nothing, so the diagnostic
    # cannot fire on a project with nothing wrong.
    it "records nothing for a class whose definition builds cleanly" do
      File.write(File.join(tmpdir, "widget.rbs"), "class Widget\n  def bar: () -> void\nend\n")
      loader = described_class.new(signature_paths: [tmpdir])

      expect(loader.instance_definition("Widget")).not_to be_nil
      expect(loader.definition_build_failures).to be_empty
    end

    # Issue #997 — `RBS::NoTypeFoundError` is a DIFFERENT failure kind than the duplicate-declaration
    # examples above: one declaration names a type that does not exist, not two declarations colliding. The
    # fifth tuple element ({RbsLoader#unresolved_type_name_detail}) is what
    # `DiagnosticAggregator#definition_build_advice` reads to tell the two apart.
    #
    # A hand-authored `signature_paths:` `.rbs` referencing an unknown type does NOT reach
    # `NoTypeFoundError` at all — {#stub_missing_referenced_types} synthesizes an empty stub for it first
    # (ADR-5 robustness, second tier), so these fixtures go through `virtual_rbs:` instead, exactly the lane
    # {.stub_missing_referenced_types}'s own comment says is out of its bound ("bounded to `signature_paths`
    # classes") and the one an inline `# @rbs` / `#:` annotation actually rides.
    describe "an unresolvable type name (#997)" do
      def virtual_probe(comment_line = nil)
        body = +"class ProbeZZ\n"
        body << "  #{comment_line}\n" if comment_line
        body << "  def probe: (finite g) -> untyped\nend\n"
        ["virtual:rbs-inline:probe.rb", body]
      end

      it "records the token and its position, with no refinement hint absent a matching name nearby" do
        loader = described_class.new(virtual_rbs: [virtual_probe])
        allow(loader).to receive(:warn)

        expect(loader.instance_definition("ProbeZZ")).to be_nil

        _, error_class, member, _buffers, unresolved = loader.definition_build_failures.first
        expect(error_class).to eq("RBS::NoTypeFoundError")
        expect(member).to eq("finite")
        token, location, refinement_hint = unresolved
        expect(token).to eq("finite")
        expect(location).to include("virtual:rbs-inline:probe.rb")
        expect(refinement_hint).to be_nil
      end

      # The comment is what a synthesized rbs-inline buffer echoes verbatim above the member it generates
      # (`Effects::InlineAnchor`'s "annotation echo") — reproduced by hand here to exercise the textual scan
      # without depending on the rbs-inline plugin.
      it "names the full refinement when the truncated token is followed by a registered compound name" do
        loader = described_class.new(virtual_rbs: [virtual_probe("# @rbs g: finite-float")])
        allow(loader).to receive(:warn)

        expect(loader.instance_definition("ProbeZZ")).to be_nil

        _, _, _, _, unresolved = loader.definition_build_failures.first
        _token, _location, refinement_hint = unresolved
        expect(refinement_hint).to eq("finite-float")
      end

      # A coincidental `token-suffix` that is not a REGISTERED refinement must say nothing: false positives
      # outrank a "did you mean" that would be a guess.
      it "declines the hint when the nearby compound name is not a registered refinement" do
        loader = described_class.new(virtual_rbs: [virtual_probe("# finite-nonsense")])
        allow(loader).to receive(:warn)

        expect(loader.instance_definition("ProbeZZ")).to be_nil

        _, _, _, _, unresolved = loader.definition_build_failures.first
        _token, _location, refinement_hint = unresolved
        expect(refinement_hint).to be_nil
      end

      # F4's own guarantee, extended to the new slot: a cache hit must report the SAME hint a cold run does.
      it "reports the same refinement hint on a cache-hit run as on a cold one" do
        virtual = [virtual_probe("# @rbs g: finite-float")]
        cache_store = Rigor::Cache::Store.new(root: File.join(tmpdir, ".rigor", "cache"))
        warm = described_class.new(virtual_rbs: virtual, cache_store: cache_store)
        allow(warm).to receive(:warn)
        warm.send(:env)

        loader = described_class.new(virtual_rbs: virtual, cache_store: cache_store)
        allow(loader).to receive(:warn)
        loader.instance_definition("ProbeZZ")

        _, _, _, _, unresolved = loader.definition_build_failures.first
        _token, _location, refinement_hint = unresolved
        expect(refinement_hint).to eq("finite-float")
      end
    end

    # Issue #696 review, F1 — the regression gate for the BLOCKER. The whole-universe walk behind
    # `#prewarm` / `#reflection` is a cache-warming implementation detail, so what it discovers must not
    # reach the diagnostic: otherwise the reported class list depends on whether a pool warmed a cache, and
    # the same project reports differently under `--workers=N` than under `--workers=0` — the "reports less
    # depending on how you ran it" defect the diagnostic exists to end. The stderr banner stays armed there,
    # unchanged.
    #
    # The first cut of this fix suppressed recording in `instance_definitions_table` /
    # `singleton_definitions_table`, which record nothing either way. The producers that were actually
    # recording are `RbsClassTypeParamNames` and `RbsClassAncestorTable`, which walk `each_known_class_name`
    # through the PUBLIC `#instance_definition` — and only on a COLD store, since a warm one serves the
    # table from disk and never walks. That is why this example needs a real store and a cold one: with a
    # nil store `#prewarm` returns immediately and executes none of this.
    #
    # On a fresh checkout with default workers (i.e. CI) the un-suppressed walk made one `class Object`
    # duplicate report 1,336 classes where every other configuration reported 3.
    it "does not record from a cold-store pre-warm, only from what the analysis demanded" do
      write_duplicate_method_rbs(tmpdir)
      cache_store = Rigor::Cache::Store.new(root: File.join(tmpdir, ".rigor", "cache"))
      loader = described_class.new(signature_paths: [tmpdir], cache_store: cache_store)
      messages = []
      allow(loader).to receive(:warn) { |msg| messages << msg }

      loader.prewarm

      expect(loader.definition_build_failures).to be_empty
      # Non-vacuity: the walk really did reach the failing build — it just must not feed the diagnostic.
      expect(messages.grep(/RBS definition build failed/)).not_to be_empty
      # And the memoised nil must not swallow the real demand that follows. Recording from the rescue
      # cannot satisfy this: after the walk, the rescue never runs again for this class.
      expect(loader.instance_definition("Widget")).to be_nil
      expect(loader.definition_build_failures.map(&:first)).to eq(["Widget"])
    end

    # Issue #696 review, second pass — the BLOCKER. `RbsHierarchy` used to fetch `RbsClassAncestorTable`
    # directly, bypassing the loader's marked accessor, and branched on `cache_store`: a whole-universe
    # table build with a store, a single-class demand without one. Same project, same question, three
    # answers — 504 classes on a cold store, 0 on a warm one, 2 with no store. Reached from
    # `Environment#class_ordering` whenever two RBS-declared classes are compared (`raise SomeGemError`,
    # `rescue`, `is_a?`), and on the DEFAULT `--workers=0` path nothing pre-warms the store first, so the
    # cold answer was the one written into the run-result cache and replayed.
    #
    # Ordering two classes is not the analysis asking whether either one's methods resolve, so neither side
    # feeds the diagnostic now.
    it "reports nothing from a class-ordering query, in any cache state" do
      write_duplicate_method_rbs(tmpdir)
      root = File.join(tmpdir, ".rigor", "cache")
      cold = described_class.new(signature_paths: [tmpdir], cache_store: Rigor::Cache::Store.new(root: root))
      warm = described_class.new(signature_paths: [tmpdir], cache_store: Rigor::Cache::Store.new(root: root))
      none = described_class.new(signature_paths: [tmpdir], cache_store: nil)
      [cold, warm, none].each { |loader| allow(loader).to receive(:warn) }

      orderings = [cold, warm, none].map { |loader| loader.class_ordering("Widget", "Object") }
      failures = [cold, warm, none].map(&:definition_build_failures)

      expect(failures).to eq([[], [], []])
      # Non-vacuity and the must-still-succeed half: the query really was answered, identically in all
      # three states. A hierarchy that silently returned `:unknown` everywhere would satisfy the line above.
      expect(orderings.uniq.size).to eq(1)
      expect(orderings.first).to eq(:unknown) # `Widget` is the class whose build fails here
    end

    # The ordering ANSWERS are what the branch removal must not move, so they are pinned on a healthy sig
    # set where the relationships are real.
    it "answers class_ordering identically in every cache state on a healthy sig set" do
      File.write(File.join(tmpdir, "widget.rbs"), "class Widget\n  def bar: () -> void\nend\n")
      root = File.join(tmpdir, ".rigor", "cache")
      loaders = [described_class.new(signature_paths: [tmpdir], cache_store: Rigor::Cache::Store.new(root: root)),
                 described_class.new(signature_paths: [tmpdir], cache_store: Rigor::Cache::Store.new(root: root)),
                 described_class.new(signature_paths: [tmpdir], cache_store: nil)]
      pairs = [%w[String Object], %w[Object String], %w[String Integer], %w[StandardError Exception]]

      answers = loaders.map { |loader| pairs.map { |l, r| loader.class_ordering(l, r) } }

      expect(answers.uniq.size).to eq(1)
      expect(answers.first).to eq(%i[subclass superclass disjoint subclass])
    end

    it "does not record from the eager definitions table either" do
      write_duplicate_method_rbs(tmpdir)
      loader = described_class.new(signature_paths: [tmpdir])
      messages = []
      allow(loader).to receive(:warn) { |msg| messages << msg }

      loader.send(:instance_definitions_table)

      expect(loader.definition_build_failures).to be_empty
      expect(messages.grep(/RBS definition build failed/)).not_to be_empty
      loader.instance_definition("Widget")
      expect(loader.definition_build_failures.map(&:first)).to eq(["Widget"])
    end
  end

  describe "#class_type_param_names (Slice 4 phase 2d)" do
    it "returns Array's single element type parameter" do
      expect(loader.class_type_param_names("Array")).to eq([RbsCoreTypeParams.array_element])
    end

    it "returns Hash's [:K, :V]" do
      expect(loader.class_type_param_names("Hash")).to eq(%i[K V])
    end

    it "returns an empty array for non-generic classes" do
      expect(loader.class_type_param_names("Integer")).to eq([])
      expect(loader.class_type_param_names("String")).to eq([])
    end

    it "returns an empty array for unknown classes (fail-soft)" do
      expect(loader.class_type_param_names("ThisClassDoesNotExist123")).to eq([])
    end
  end

  describe "#class_ordering" do
    it "compares core inheritance through RBS ancestors" do
      expect(loader.class_ordering("Integer", "Numeric")).to eq(:subclass)
      expect(loader.class_ordering("Numeric", "Integer")).to eq(:superclass)
      expect(loader.class_ordering("Integer", "String")).to eq(:disjoint)
    end

    it "returns unknown when either class is absent" do
      expect(loader.class_ordering("Integer", "ThisClassDoesNotExist123")).to eq(:unknown)
    end
  end

  describe "#class_decl_paths" do
    # Regression: `class_decl_paths` called `entry.primary_decl` unguarded, which only exists on RBS 4.x. Under RBS 3.x
    # (allowed by the gemspec `rbs >= 3.0, < 5.0`, which exposes `entry.primary` instead) `rigor check` crashed with
    # `undefined method 'primary_decl'`. The shared `primary_decl_for` helper normalises both shapes, so this maps every
    # loaded class to the file its first declaration came from across the whole range.
    it "maps core classes to the RBS source file of their first declaration" do
      paths = loader.class_decl_paths
      expect(paths).not_to be_empty
      expect(paths).to be_frozen
      expect(paths["::Integer"]).to be_a(String)
      expect(paths["::Integer"]).to end_with(".rbs")
    end

    it "attributes a project signature_paths class to its own sig file" do
      tmpdir = Dir.mktmpdir("rigor-rbs-loader-decl-paths-spec-")
      File.write(
        File.join(tmpdir, "widget.rbs"),
        "module Acme\n  class Widget\n    def size: () -> Integer\n  end\nend\n"
      )
      project_loader = described_class.new(signature_paths: [tmpdir])
      expect(project_loader.class_decl_paths["::Acme::Widget"])
        .to eq(File.join(tmpdir, "widget.rbs"))
    ensure
      FileUtils.rm_rf(tmpdir) if tmpdir
    end
  end

  describe "env build failure short-circuit (O7)" do
    # Open item O7 (real-world Rails survey, 2026-05-15): when env build raised,
    # pre-fix the `||=` memo in `#env` did not capture the failure, so every
    # subsequent `env` access re-parsed the whole sig set (~100x per-file).
    # Project-vs-bundled `DuplicatedDeclarationError`s are quarantined per-file
    # since #777; this describe keeps the *unrecoverable* failure memoisation
    # contract by stubbing `build_env_for` to raise.
    let(:tmpdir) { Dir.mktmpdir("rigor-rbs-loader-conflict-spec-") }

    after { FileUtils.rm_rf(tmpdir) }

    def force_unrecoverable_build!(loader)
      error = Class.new(RBS::BaseError) do
        def message = "forced unrecoverable build failure"
      end.new
      allow(loader).to receive(:warn)
      allow(described_class).to receive(:build_env_for).and_raise(error)
      error
    end

    it "memoises an unrecoverable failure so env rebuilds only once" do
      loader = described_class.new(signature_paths: [tmpdir])
      force_unrecoverable_build!(loader)
      10.times { loader.send(:env) }
      expect(described_class).to have_received(:build_env_for).at_most(:once)
      expect(loader.send(:env)).to be_nil
    end

    it "emits a single warning for an unrecoverable env-build failure" do
      loader = described_class.new(signature_paths: [tmpdir])
      messages = []
      allow(loader).to receive(:warn) { |msg| messages << msg }
      error = Class.new(RBS::BaseError) do
        def message = "forced unrecoverable build failure"
      end.new
      allow(described_class).to receive(:build_env_for).and_raise(error)
      3.times { loader.send(:env) }
      expect(messages.size).to eq(1)
      expect(messages.first).to include("RBS environment build failed")
    end

    it "returns empty results from each_known_class_name / class_decl_paths when env is nil" do
      loader = described_class.new(signature_paths: [tmpdir])
      force_unrecoverable_build!(loader)
      expect(loader.each_known_class_name.to_a).to eq([])
      expect(loader.class_decl_paths).to eq({})
      expect(loader.constant_names).to eq([])
      expect(loader.class_known?("String")).to be(false)
    end
  end

  describe "project signature collision quarantine (issue #777)" do
    # A `signature_paths:` file that parses but kind-collides with bundled RBS
    # (`class Base64` vs bundled `module Base64`) used to raise
    # `RBS::DuplicatedDeclarationError` and collapse the WHOLE env to nil —
    # Greeter, core, and every other signature vanished, so dependent
    # diagnostics (e.g. a `lenght` typo) silently disappeared and the run
    # looked clean. Quarantine the conflicting project file only.
    let(:tmpdir) { Dir.mktmpdir("rigor-rbs-loader-collision-spec-") }

    after { FileUtils.rm_rf(tmpdir) }

    before do
      skip "requires the sources-based RBS::Environment (rbs 4.x)" unless RBS::Environment.new.respond_to?(:sources)
    end

    def build_loader
      loader = described_class.new(
        libraries: Rigor::Environment::DEFAULT_LIBRARIES,
        signature_paths: [tmpdir]
      )
      allow(loader).to receive(:warn)
      loader
    end

    it "keeps the env usable when a project class collides with a bundled module" do
      File.write(File.join(tmpdir, "base64.rbs"),
                 "class Base64\n  def self.encode64: (String) -> String\nend\n")
      File.write(File.join(tmpdir, "greeter.rbs"),
                 "class Greeter\n  def greet: () -> String\nend\n")
      loader = build_loader
      env = loader.send(:env)
      expect(env).not_to be_nil
      expect(loader.env_build_failure).to be_nil
      expect(loader.class_known?("Greeter")).to be(true)
      expect(loader.class_known?("String")).to be(true)
      expect(loader.class_known?("Base64")).to be(true) # bundled module remains
      quarantined_paths = loader.quarantined_signatures.map(&:first)
      expect(quarantined_paths).to include(File.join(tmpdir, "base64.rbs"))
      expect(quarantined_paths).not_to include(File.join(tmpdir, "greeter.rbs"))
    end

    it "does not quarantine a same-kind reopen of the bundled module" do
      File.write(File.join(tmpdir, "base64.rbs"),
                 "module Base64\n  def self.encode64: (String) -> String\nend\n")
      File.write(File.join(tmpdir, "greeter.rbs"),
                 "class Greeter\n  def greet: () -> String\nend\n")
      loader = build_loader
      expect(loader.send(:env)).not_to be_nil
      expect(loader.quarantined_signatures).to be_empty
      expect(loader.class_known?("Greeter")).to be(true)
    end

    it "warns once naming the collision-quarantined file" do
      File.write(File.join(tmpdir, "base64.rbs"),
                 "class Base64\n  def self.encode64: (String) -> String\nend\n")
      File.write(File.join(tmpdir, "greeter.rbs"),
                 "class Greeter\n  def greet: () -> String\nend\n")
      loader = described_class.new(
        libraries: Rigor::Environment::DEFAULT_LIBRARIES,
        signature_paths: [tmpdir]
      )
      messages = []
      allow(loader).to receive(:warn) { |msg| messages << msg }
      3.times { loader.send(:env) }
      expect(messages.size).to eq(1)
      expect(messages.first).to include("QUARANTINED")
      expect(messages.first).to include(File.join(tmpdir, "base64.rbs"))
      expect(messages.first).to match(/duplicated|bundled RBS/i)
    end

    it "does not treat a path-mismatched copy of an already-loaded signature as collision-quarantined" do
      # Mirrors the suite's RbsEnvMemo: byte-identical sig content under a fresh Dir.mktmpdir with
      # relative `signature_paths:` reuses the env whose buffers still name the FIRST path. Path-only
      # membership would false-positive every memo hit as "duplicated against bundled RBS" (CI spam).
      content = "class Sink\n  def take_int: (Integer value) -> void\nend\n"
      File.write(File.join(tmpdir, "sink.rbs"), content)
      env = build_loader.send(:env)
      expect(env).not_to be_nil

      other = Dir.mktmpdir("rigor-rbs-loader-collision-other-")
      begin
        File.write(File.join(other, "sink.rbs"), content)
        reported = described_class.collision_quarantined_project_signatures(env, [other])
        expect(reported).to be_empty
      ensure
        FileUtils.rm_rf(other)
      end
    end
  end

  describe "unparseable project signature quarantine (env-build resilience)" do
    # A single unparseable user `.rbs` used to collapse the WHOLE env (`from_loader` parses all-or-nothing),
    # degrading every type-of query to Dynamic[top] — the "sig looks harmful" failure of the 2026-07-06 mastodon
    # coverage note. The loader now loads project sigs per-file and quarantines the broken one so the rest survives.
    let(:tmpdir) { Dir.mktmpdir("rigor-rbs-loader-quarantine-spec-") }

    after { FileUtils.rm_rf(tmpdir) }

    it "keeps the valid sigs when a sibling file does not parse" do
      File.write(File.join(tmpdir, "good.rbs"),
                 "module Acme\n  class Widget\n    def size: () -> Integer\n  end\nend\n")
      # A bare non-identifier record key — the exact mastodon `application_helper.rbs` failure
      # (`unexpected record key token, token=`data``) a sig-gen bug emitted for `data-contrast:`.
      File.write(File.join(tmpdir, "bad.rbs"),
                 "module Acme\n  class Broken\n    def h: () -> { data-contrast: Integer }\n  end\nend\n")
      loader = described_class.new(signature_paths: [tmpdir])
      allow(loader).to receive(:warn) # silence the quarantine notice for this assertion
      expect(loader.send(:env)).not_to be_nil
      expect(loader.class_decl_paths["::Acme::Widget"]).to eq(File.join(tmpdir, "good.rbs"))
      expect(loader.class_known?("Acme::Broken")).to be(false)
    end

    it "warns once, naming the quarantined file and its parse error" do
      File.write(File.join(tmpdir, "good.rbs"),
                 "module Acme\n  class Widget\n    def size: () -> Integer\n  end\nend\n")
      File.write(File.join(tmpdir, "bad.rbs"),
                 "module Acme\n  class Broken\n    def h: () -> { data-contrast: Integer }\n  end\nend\n")
      loader = described_class.new(signature_paths: [tmpdir])
      messages = []
      allow(loader).to receive(:warn) { |msg| messages << msg }
      3.times { loader.send(:env) }
      expect(messages.size).to eq(1)
      expect(messages.first).to include("QUARANTINED")
      expect(messages.first).to include("record key")
      expect(messages.first).to include(File.join(tmpdir, "bad.rbs"))
    end

    it "does not warn when every project sig parses" do
      File.write(File.join(tmpdir, "good.rbs"),
                 "module Acme\n  class Widget\n    def size: () -> Integer\n  end\nend\n")
      loader = described_class.new(signature_paths: [tmpdir])
      messages = []
      allow(loader).to receive(:warn) { |msg| messages << msg }
      loader.send(:env)
      expect(messages).to be_empty
    end
  end

  describe "invalid-UTF-8 project signature quarantine (pre-parser guard)" do
    # rbs 4.1 turned an invalid UTF-8 byte into a clean `ParsingError` (ruby/rbs#2983), but on the older
    # releases the gemspec supports the C lexer could infinite-loop or abort on it (ruby/rbs#2973) — a hang
    # the quarantine's rescue can never catch. Rigor therefore rejects the content BEFORE the parser on every
    # rbs version; these specs pin the guard by asserting Rigor's own note, which no rbs-emitted message
    # contains.
    let(:tmpdir) { Dir.mktmpdir("rigor-rbs-loader-encoding-spec-") }

    after { FileUtils.rm_rf(tmpdir) }

    before do
      File.write(File.join(tmpdir, "good.rbs"),
                 "module Acme\n  class Widget\n    def size: () -> Integer\n  end\nend\n")
      # `\xE9` is a bare Latin-1 é — an invalid byte in UTF-8. The declarations around it are well-formed, so
      # only the encoding (not the grammar) makes the file unusable.
      File.binwrite(File.join(tmpdir, "bad_encoding.rbs"),
                    "module Acme\n  class Broken\n    def size: () -> Integer\n  end\nend\n# caf\xE9\n")
    end

    it "keeps the valid sigs and skips the invalid-encoding file before it reaches the parser" do
      loader = described_class.new(signature_paths: [tmpdir])
      allow(loader).to receive(:warn)
      expect(loader.send(:env)).not_to be_nil
      expect(loader.class_decl_paths["::Acme::Widget"]).to eq(File.join(tmpdir, "good.rbs"))
      expect(loader.class_known?("Acme::Broken")).to be(false)
    end

    it "warns once, naming the file and Rigor's pre-parser note" do
      loader = described_class.new(signature_paths: [tmpdir])
      messages = []
      allow(loader).to receive(:warn) { |msg| messages << msg }
      3.times { loader.send(:env) }
      expect(messages.size).to eq(1)
      expect(messages.first).to include("QUARANTINED")
      expect(messages.first).to include(File.join(tmpdir, "bad_encoding.rbs"))
      expect(messages.first).to include("skipped before reaching the RBS parser")
    end

    it "skips an invalid-encoding virtual RBS contribution without pulling the env down" do
      bad_virtual = ["virtual:test:/app/lib/bad.rb", "module VirtualBad\nend\n# caf\xE9\n".b.force_encoding(Encoding::UTF_8)]
      clean_virtual = ["virtual:test:/app/lib/ok.rb", "module VirtualOk\nend\n"]
      loader = described_class.new(signature_paths: [tmpdir], virtual_rbs: [bad_virtual, clean_virtual])
      allow(loader).to receive(:warn)
      expect(loader.send(:env)).not_to be_nil
      expect(loader.class_known?("VirtualOk")).to be(true)
      expect(loader.class_known?("VirtualBad")).to be(false)
    end
  end

  describe "missing-namespace synthesis (ADR-5 robustness)" do
    # A project sig set that declares qualified names without ever declaring the enclosing namespace is invalid upstream
    # (`rbs validate` rejects it); pre-fix every method on every such class degraded to Dynamic[Top] because
    # `build_instance` raised `NoTypeFoundError`. The loader now synthesizes the missing `module` so the otherwise-inert
    # signatures resolve.
    let(:tmpdir) { Dir.mktmpdir("rigor-rbs-loader-namespace-spec-") }

    after { FileUtils.rm_rf(tmpdir) }

    it "resolves an instance method declared under a never-declared namespace" do
      File.write(
        File.join(tmpdir, "qualified.rbs"),
        "class Acme::Widget\n  def size: () -> Integer\nend\n"
      )
      loader = described_class.new(signature_paths: [tmpdir])
      method = loader.instance_method(class_name: "Acme::Widget", method_name: :size)
      expect(method).not_to be_nil
      expect(method.method_types.map(&:to_s)).to eq(["() -> ::Integer"])
    end

    it "reports the synthesized namespace name(s), shallowest-first" do
      File.write(
        File.join(tmpdir, "nested.rbs"),
        "class Acme::Sub::Widget\n  def size: () -> Integer\nend\n"
      )
      loader = described_class.new(signature_paths: [tmpdir])
      expect(loader.synthesized_namespaces).to eq(["Acme", "Acme::Sub"])
    end

    it "is a no-op for a well-formed sig set that declares its namespace" do
      File.write(
        File.join(tmpdir, "wellformed.rbs"),
        "module Acme\n  class Widget\n    def size: () -> Integer\n  end\nend\n"
      )
      loader = described_class.new(signature_paths: [tmpdir])
      expect(loader.synthesized_namespaces).to eq([])
      expect(loader.instance_method(class_name: "Acme::Widget", method_name: :size)).not_to be_nil
    end

    it "recovers the synthesized names from the marshalled env cache" do
      File.write(
        File.join(tmpdir, "qualified.rbs"),
        "class Acme::Widget\n  def size: () -> Integer\nend\n"
      )
      cache_store = Rigor::Cache::Store.new(root: File.join(tmpdir, ".rigor", "cache"))
      described_class.new(signature_paths: [tmpdir], cache_store: cache_store).send(:env) # populate cache
      fresh = described_class.new(signature_paths: [tmpdir], cache_store: cache_store)
      expect(fresh.synthesized_namespaces).to eq(["Acme"])
    end
  end

  describe "referenced-type stub synthesis (ADR-5 robustness)" do
    # A single reference to a type no loaded signature declares makes RBS's per-class build fail wholesale, so EVERY
    # method on the referencing class degrades to Dynamic[Top]. Stubbing the missing type lets the rest of the class
    # build.
    let(:tmpdir) { Dir.mktmpdir("rigor-rbs-loader-stub-spec-") }

    after { FileUtils.rm_rf(tmpdir) }

    it "resolves the unaffected methods of a class that references an undeclared type" do
      File.write(
        File.join(tmpdir, "widget.rbs"),
        <<~RBS
          module Acme
            class Widget
              def size: () -> Integer
              def remote: () -> Net::FakeService
            end
          end
        RBS
      )
      loader = described_class.new(signature_paths: [tmpdir])
      # `size` does not touch the missing type and must resolve...
      expect(loader.instance_method(class_name: "Acme::Widget", method_name: :size)).not_to be_nil
      # ...and the missing referenced type is reported as stubbed.
      expect(loader.synthesized_stub_types).to include("Net::FakeService")
    end

    it "folds namespace + stub names into synthesized_type_names for dispatch" do
      File.write(
        File.join(tmpdir, "widget.rbs"),
        "class Acme::Widget\n  def remote: () -> Net::FakeService\nend\n"
      )
      loader = described_class.new(signature_paths: [tmpdir])
      names = loader.synthesized_type_names
      expect(names).to be_a(Set)
      expect(names).to include("Net::FakeService")
    end

    it "is a no-op for a sig set whose references all resolve" do
      File.write(
        File.join(tmpdir, "widget.rbs"),
        "module Acme\n  class Widget\n    def size: () -> Integer\n  end\nend\n"
      )
      loader = described_class.new(signature_paths: [tmpdir])
      expect(loader.synthesized_stub_types).to eq([])
    end

    it "does not collapse the env when a class references its own nested type (2026-07-04 redmine)" do
      # The stub sweep must stub only the missing leaf (`GitAdapter::Revision`), never re-declare the already-declared
      # `GitAdapter` as a `module` — that class-vs-module kind mismatch made `resolve_type_names` raise
      # DuplicatedDeclarationError and nulled the WHOLE env (every type-of query → Dynamic[Top]). The exact shape `rigor
      # sig-gen` emitted for a subclass whose sig dropped the superclass.
      File.write(
        File.join(tmpdir, "adapter.rbs"),
        <<~RBS
          module Scm
            class GitAdapter
              def lastrev: () -> (Scm::GitAdapter::Revision | nil)
            end
          end
        RBS
      )
      loader = described_class.new(signature_paths: [tmpdir])

      # The env builds (non-nil), so the declared method resolves...
      expect(loader.send(:env)).not_to be_nil
      expect(loader.instance_method(class_name: "Scm::GitAdapter", method_name: :lastrev)).not_to be_nil
      # ...and the missing nested leaf is the only thing stubbed.
      expect(loader.synthesized_stub_types).to include("Scm::GitAdapter::Revision")
    end

    it "stubs a dangling type-alias reference as a `type` alias, not a class (#237)" do
      # `type` and `interface` names are unparseable as `class <name>`, so the pre-#237 shape emitted a buffer
      # RBS rejected — and because the batch shared one buffer, the fail-soft rescue discarded EVERY stub in
      # it. herb ships 48 signature files whose 74 missing names are all dangling aliases, so the pass was a
      # complete no-op there.
      File.write(
        File.join(tmpdir, "widget.rbs"),
        "class Acme::Widget\n  def serialize: () -> serialized_widget\nend\n"
      )
      loader = described_class.new(signature_paths: [tmpdir])

      expect(loader.instance_method(class_name: "Acme::Widget", method_name: :serialize)).not_to be_nil
      alias_names = loader.send(:env).type_alias_decls.keys.map { |name| name.to_s.sub(/\A::/, "") }
      expect(alias_names).to include("serialized_widget")
    end

    it "stubs a dangling interface reference as an `interface`" do
      File.write(
        File.join(tmpdir, "widget.rbs"),
        "class Acme::Widget\n  def sink: () -> _Writable\nend\n"
      )
      loader = described_class.new(signature_paths: [tmpdir])

      expect(loader.instance_method(class_name: "Acme::Widget", method_name: :sink)).not_to be_nil
      interface_names = loader.send(:env).interface_decls.keys.map { |name| name.to_s.sub(/\A::/, "") }
      expect(interface_names).to include("_Writable")
    end

    it "lists every method name declared by a real (non-stubbed) interface" do
      File.write(
        File.join(tmpdir, "readable.rbs"),
        "interface _Readable\n  def read: () -> String\n  def close: () -> void\nend\n"
      )
      loader = described_class.new(signature_paths: [tmpdir])

      expect(loader.interface_method_names("_Readable")).to contain_exactly(:read, :close)
    end

    it "returns nil for an interface name that does not resolve" do
      loader = described_class.new(signature_paths: [tmpdir])

      expect(loader.interface_method_names("_NoSuchInterface")).to be_nil
    end

    it "lands class, namespace, interface and alias stubs from one batch" do
      # All four kinds in a single missing set — the shape that used to take the whole batch down with it,
      # since one buffer carried every declaration.
      File.write(
        File.join(tmpdir, "widget.rbs"),
        <<~RBS
          class Acme::Widget
            def remote: () -> Net::FakeService
            def sink: () -> _Writable
            def serialize: () -> serialized_widget
          end
        RBS
      )
      loader = described_class.new(signature_paths: [tmpdir])
      env = loader.send(:env)

      expect(loader.synthesized_stub_types).to include("Net", "Net::FakeService")
      expect(env.interface_decls.keys.map(&:to_s)).to include("::_Writable")
      expect(env.type_alias_decls.keys.map(&:to_s)).to include("::serialized_widget")
      # Every method still resolves: the class built.
      %i[remote sink serialize].each do |method_name|
        expect(loader.instance_method(class_name: "Acme::Widget", method_name: method_name)).not_to be_nil
      end
    end

    it "keeps the rest of a batch when one declaration fails validation" do
      # The per-declaration check is what bounds a bad declaration to itself. Every kind this synthesis emits
      # parses today (qualified `type` / `interface` included), so the rejection is injected rather than
      # spelled in RBS — the guard exists for a kind we get wrong, or an rbs grammar shift inside the
      # supported `>= 3.0, < 5.0` range.
      # Two classes, one missing name each, so both names reach the SAME batch (RBS surfaces only the first
      # missing reference per class, so two references on one class would arrive in separate passes).
      File.write(
        File.join(tmpdir, "widget.rbs"),
        <<~RBS
          class Acme::Widget
            def sink: () -> _Writable
          end

          class Acme::Gadget
            def remote: () -> Net::FakeService
          end
        RBS
      )
      allow(described_class).to receive(:parseable_rbs?).and_wrap_original do |original, source|
        source.start_with?("interface") ? false : original.call(source)
      end
      loader = described_class.new(signature_paths: [tmpdir])

      expect(loader.synthesized_stub_types).to include("Net::FakeService")
      expect(loader.send(:env).interface_decls.keys.map(&:to_s)).not_to include("::_Writable")
    end

    it "stops the fixpoint on a pass that appends nothing instead of burning MAX_STUB_PASSES" do
      # With nothing landing, detection re-reports the identical set forever. Before #237 the iteration cap was
      # the only stop, so the full detection sweep ran five times over (measured on herb, where every one of
      # the 74 missing names was discarded).
      File.write(
        File.join(tmpdir, "widget.rbs"),
        "class Acme::Widget\n  def remote: () -> Net::FakeService\nend\n"
      )
      allow(described_class).to receive(:parseable_rbs?).and_return(false)
      passes = 0
      allow(described_class).to receive(:unresolved_referenced_types).and_wrap_original do |original, *args|
        passes += 1
        original.call(*args)
      end
      loader = described_class.new(signature_paths: [tmpdir])
      loader.send(:env)

      expect(passes).to eq(1)
      expect(loader.synthesized_stub_types).to eq([])
    end

    it "still iterates when a stub exposes a deeper missing reference" do
      # The progress guard must not cost the case MAX_STUB_PASSES exists for: RBS surfaces only the first
      # missing reference per class per build, so a class with two of them needs a second pass.
      File.write(
        File.join(tmpdir, "widget.rbs"),
        <<~RBS
          class Acme::Widget
            def one: () -> Net::FakeService
            def two: () -> Net::OtherService
          end
        RBS
      )
      passes = 0
      allow(described_class).to receive(:unresolved_referenced_types).and_wrap_original do |original, *args|
        passes += 1
        original.call(*args)
      end
      loader = described_class.new(signature_paths: [tmpdir])

      expect(loader.synthesized_stub_types).to include("Net::FakeService", "Net::OtherService")
      expect(passes).to be > 1
    end

    it "does not re-stub a leaf whose namespace prefix is already a declared class" do
      # `append_stub_declarations` mirrors `collect_missing_namespaces`'s `declared.include?` guard: an enclosing prefix
      # already present in the env is never re-emitted.
      File.write(
        File.join(tmpdir, "adapter.rbs"),
        <<~RBS
          class Outer::Base
            def x: () -> Outer::Base::Nested
          end
        RBS
      )
      loader = described_class.new(signature_paths: [tmpdir])

      expect(loader.send(:env)).not_to be_nil
      expect(loader.synthesized_stub_types).to include("Outer::Base::Nested")
      expect(loader.synthesized_stub_types).not_to include("Outer::Base")
    end
  end

  describe "referenced-type detection agrees with the builder sweep (#207)" do
    # #207 replaced the detection half of the stub pass: it built every project class with a throwaway
    # `RBS::DefinitionBuilder` (7.84M allocations, a third of a cold `check lib`) and read the missing name out
    # of `NoTypeFoundError`. The sweep survives HERE, as the oracle the static walk must keep agreeing with —
    # `docs/notes/20260730-stub-pass1-static-detection-evaluation.md` is the corpus-scale version of this test.
    let(:tmpdir) { Dir.mktmpdir("rigor-rbs-loader-detect-spec-") }

    after { FileUtils.rm_rf(tmpdir) }

    def builder_sweep(env, project_files)
      missing = []
      env.class_decls.each do |type_name, entry|
        next unless described_class.send(:project_entry?, entry, project_files)

        if Gem::Version.new(RBS::VERSION) >= Gem::Version.new("4.3")
          # RBS 4.3's builder is lazy for member types of non-generic classes: it no longer raises
          # `NoTypeFoundError` for an unresolvable reference there, so an independent builder sweep would
          # report nothing for those positions. The loader's own post-build check
          # (`first_unresolved_reference`) is the sweep production relies on there; run it against the
          # captured first-pass env so the comparison still pins the position classification. On this
          # line the sweep is the check under review, so the comparison cannot catch a position BOTH
          # walks miss (say a future member kind neither covers); the generic-live example below keeps
          # one real-builder oracle honest, since 4.3 still validates generic classes eagerly.
          # Both sides run this one walk (#4102), as the eager builder's two builds did.
          found = described_class.send(:first_unresolved_reference, env, entry)
          missing << found[0].relative!.to_s if found
        else
          builder = RBS::DefinitionBuilder.new(env: env)
          %i[build_instance build_singleton].each do |build|
            builder.public_send(build, type_name)
          rescue RBS::NoTypeFoundError => e
            name = e.message[/Could not find (\S+)/, 1]
            missing << name.sub(/\A::/, "") if name
          rescue RBS::BaseError
            nil # other build failures are not this pass's to repair
          end
        end
      end
      missing.uniq
    end

    # Both detectors, run against the FIRST pass's env (later passes see the stubs already appended). Each
    # fixture class carries exactly one missing name, so the builder's one-error-per-class limit cannot hide a
    # difference.
    def detect_both(source)
      File.write(File.join(tmpdir, "shapes.rbs"), source)
      captured = nil
      allow(described_class).to receive(:unresolved_referenced_types).and_wrap_original do |original, *args|
        env, project_files = args
        result = original.call(*args)
        captured ||= { builder: builder_sweep(env, project_files).sort, static: result.sort }
        result
      end
      described_class.new(signature_paths: [tmpdir]).send(:env)
      captured
    end

    # Fixture sources live outside the examples so each one reads as a table of positions rather than a wall
    # of heredoc.
    def validated_positions
      <<~RBS
        class ShapeReturn
          def x: () -> RigorGoneReturn
        end

        class ShapeParam
          def x: (RigorGoneParam a) -> void
        end

        class ShapeNested
          def x: () -> RigorGoneNested::Deep
        end

        class ShapeGenericArg
          def x: () -> Array[RigorGoneGenericArg]
        end

        class ShapeGenericMember[T]
          def x: () -> RigorGoneGenericMember
        end

        class ShapeAttr
          attr_reader v: RigorGoneAttr
        end

        class ShapeBlockParam
          def x: () { (RigorGoneBlockParam) -> void } -> void
        end

        class ShapeInterface
          def x: () -> _RigorGoneInterface
        end

        class ShapeAlias
          def x: () -> rigor_gone_alias
        end

        class ShapeSuperArgs < Array[RigorGoneSuperArg]
        end

        class ShapeMixinArgs
          include Enumerable[RigorGoneMixinArg]
        end

        module ShapeSelfTypeArgs : Enumerable[RigorGoneSelfTypeArg]
        end
      RBS
    end

    # `validate_type_params` skips `initialize` and is never called for the singleton side, instance-variable
    # types are imported without validation, a missing super-class / mixin NAME raises a different error this
    # pass has never stubbed, and the methods a class imports from an interface are not variance-walked.
    # Reporting these anyway cost allocations on the corpus and changed no diagnostic, so the walk stops
    # exactly where the builder stopped.
    def unvalidated_positions
      <<~RBS
        class ShapeInitializeOnly
          def initialize: (RigorGoneInitialize a) -> void
        end

        class ShapeSingletonOnly
          def self.x: () -> RigorGoneSingleton
        end

        class ShapeIvarOnly
          @v: RigorGoneIvar
        end

        class ShapeSuperName < RigorGoneSuperName
        end

        class ShapeMixinName
          include RigorGoneMixinName
        end

        class ShapeAliasBody
          type body = RigorGoneAliasBody
          def x: () -> body
        end

        interface _RigorProbe
          def x: () -> RigorGoneFromInterface
        end

        class ShapeIncludesInterface
          include _RigorProbe
        end
      RBS
    end

    # Issue #3954 (review Minor 1) — on the lazy line the sweep above is the post-check itself, so
    # keep one position where the REAL 4.3 builder still raises eagerly: a generic class's member
    # type (`validate_type_params` early-returns only when type params are empty).
    it "sees the real builder raise for a generic class's dangling member type on the lazy line" do
      skip "only the lazy (4.3+) builder skips non-generic member types" if
        Gem::Version.new(RBS::VERSION) < Gem::Version.new("4.3")

      File.write(File.join(tmpdir, "shapes.rbs"), <<~RBS)
        class ShapeGenericLive[T]
          def x: () -> RigorGoneLiveGeneric
        end
      RBS
      captured_env = nil
      allow(described_class).to receive(:unresolved_referenced_types).and_wrap_original do |original, *args|
        captured_env ||= args.first
        original.call(*args)
      end
      described_class.new(signature_paths: [tmpdir]).send(:env)

      builder = RBS::DefinitionBuilder.new(env: captured_env)
      expect { builder.build_instance(RBS::TypeName.parse("::ShapeGenericLive")) }
        .to raise_error(RBS::NoTypeFoundError)
    end

    it "reports the same names for every position the builder validates" do
      result = detect_both(validated_positions)

      expect(result[:static]).to eq(result[:builder])
      expect(result[:static]).to include(
        "RigorGoneReturn", "RigorGoneParam", "RigorGoneNested::Deep", "RigorGoneGenericArg", "RigorGoneAttr",
        "RigorGoneBlockParam", "_RigorGoneInterface", "rigor_gone_alias", "RigorGoneSuperArg",
        "RigorGoneMixinArg", "RigorGoneSelfTypeArg", "RigorGoneGenericMember"
      )
    end

    it "reports nothing for the positions the builder does not validate" do
      result = detect_both(unvalidated_positions)

      # Issue #4102 — on the lazy (4.3+) line the sweep is Rigor's post-build check, which mirrors the eager
      # builder and leaves the singleton side unvalidated, so `RigorGoneSingleton` is unreported on both lines.
      expect(result[:static]).to eq(result[:builder])
      expect(result[:static]).to be_empty
    end
  end

  describe "env via cache_store (v0.0.9 C2)" do
    let(:tmpdir) { Dir.mktmpdir("rigor-rbs-loader-env-spec-") }
    let(:cache_store) { Rigor::Cache::Store.new(root: File.join(tmpdir, ".rigor", "cache")) }

    after { FileUtils.rm_rf(tmpdir) }

    it "uses the cached env so a fresh loader sharing the store never rebuilds" do
      first = described_class.new(cache_store: cache_store)
      first.send(:env) # force build + cache write

      allow(described_class).to receive(:build_env_for).and_call_original
      second = described_class.new(cache_store: cache_store)
      second.send(:env)
      expect(described_class).not_to have_received(:build_env_for)
    end

    it "keeps instance_method lookups working on the cached env" do
      first = described_class.new(cache_store: cache_store)
      first.instance_method(class_name: "Hash", method_name: :fetch)

      second = described_class.new(cache_store: cache_store)
      method_def = second.instance_method(class_name: "Hash", method_name: :fetch)
      expect(method_def).to be_a(RBS::Definition::Method)
    end
  end

  describe "#class_type_param_names via cache_store (v0.0.9 A)" do
    let(:tmpdir) { Dir.mktmpdir("rigor-rbs-loader-type-params-spec-") }
    let(:cache_store) { Rigor::Cache::Store.new(root: File.join(tmpdir, ".rigor", "cache")) }

    after { FileUtils.rm_rf(tmpdir) }

    it "matches the uncached path for generic and non-generic classes" do
      cached = described_class.new(cache_store: cache_store)
      uncached = described_class.new
      %w[Array Hash Integer ::Set].each do |class_name|
        expect(cached.class_type_param_names(class_name)).to eq(uncached.class_type_param_names(class_name))
      end
    end

    it "returns an empty array for unknown class names" do
      cached = described_class.new(cache_store: cache_store)
      expect(cached.class_type_param_names("ThisClassDoesNotExist123")).to eq([])
    end

    it "uses the cached table so a fresh loader sharing the store never builds a definition" do
      first = described_class.new(cache_store: cache_store)
      first.class_type_param_names("Array")

      second = described_class.new(cache_store: cache_store)
      allow(second).to receive(:instance_definition).and_call_original
      second.class_type_param_names("Array")
      second.class_type_param_names("Hash")
      expect(second).not_to have_received(:instance_definition)
    end

    # #775 — the answer is memoised per class name and shared, so it is frozen: a caller that tries to
    # mutate it raises instead of corrupting the cached payload, and the next call still reads the table.
    it "answers a frozen list so callers cannot mutate the cached payload" do
      cached = described_class.new(cache_store: cache_store)
      a = cached.class_type_param_names("Array")
      expect(a).to be_frozen
      expect { a << :Mutated }.to raise_error(FrozenError)
      expect(cached.class_type_param_names("Array")).to eq([RbsCoreTypeParams.array_element])
    end
  end

  describe "#class_ordering via cache_store (v0.0.9 B)" do
    let(:tmpdir) { Dir.mktmpdir("rigor-rbs-loader-ordering-spec-") }
    let(:cache_store) { Rigor::Cache::Store.new(root: File.join(tmpdir, ".rigor", "cache")) }

    after { FileUtils.rm_rf(tmpdir) }

    it "matches the uncached path for known and unknown class pairs" do
      cached = described_class.new(cache_store: cache_store)
      uncached = described_class.new
      [%w[Integer Numeric], %w[Numeric Integer], %w[Integer String]].each do |lhs, rhs|
        expect(cached.class_ordering(lhs, rhs)).to eq(uncached.class_ordering(lhs, rhs))
      end
    end

    it "uses the cached ancestor table so a fresh loader sharing the store never builds a definition" do
      first = described_class.new(cache_store: cache_store)
      first.class_ordering("Integer", "Numeric")

      second = described_class.new(cache_store: cache_store)
      allow(second).to receive(:instance_definition).and_call_original
      second.class_ordering("Integer", "Numeric")
      second.class_ordering("String", "Object")
      expect(second).not_to have_received(:instance_definition)
    end
  end

  describe "#class_known? via cache_store (v0.0.9 group C)" do
    let(:tmpdir) { Dir.mktmpdir("rigor-rbs-loader-class-known-spec-") }
    let(:cache_store) { Rigor::Cache::Store.new(root: File.join(tmpdir, ".rigor", "cache")) }

    after { FileUtils.rm_rf(tmpdir) }

    it "matches the uncached path for known and unknown names" do
      cached = described_class.new(cache_store: cache_store)
      uncached = described_class.new
      %w[Integer Object Hash ThisClassDoesNotExist123].each do |name|
        expect(cached.class_known?(name)).to eq(uncached.class_known?(name))
      end
    end

    it "uses the cached set so a fresh loader sharing the store never re-walks env decls" do
      first = described_class.new(cache_store: cache_store)
      first.class_known?("Integer")

      second = described_class.new(cache_store: cache_store)
      allow(second).to receive(:each_known_class_name).and_call_original
      second.class_known?("Integer")
      second.class_known?("ThisClassDoesNotExist123")
      expect(second).not_to have_received(:each_known_class_name)
    end
  end

  describe "#constant_type via cache_store (v0.0.9 group A slice 2)" do
    let(:tmpdir) { Dir.mktmpdir("rigor-rbs-loader-cache-spec-") }
    let(:cache_store) { Rigor::Cache::Store.new(root: File.join(tmpdir, ".rigor", "cache")) }

    after { FileUtils.rm_rf(tmpdir) }

    it "returns the same translated type as the uncached path" do
      uncached = described_class.new
      cached = described_class.new(cache_store: cache_store)
      expect(cached.constant_type("Math::PI")).to eq(uncached.constant_type("Math::PI"))
    end

    it "returns nil for unknown constant names under the cached path" do
      cached = described_class.new(cache_store: cache_store)
      expect(cached.constant_type("Math::ThisConstantDoesNotExist123")).to be_nil
    end

    it "uses the on-disk cache so a fresh loader sharing the store never builds env" do
      first = described_class.new(cache_store: cache_store)
      first.constant_type("Math::PI")

      second = described_class.new(cache_store: cache_store)
      allow(second).to receive(:each_constant_decl).and_call_original
      second.constant_type("Math::PI")
      expect(second).not_to have_received(:each_constant_decl)
    end
  end

  # Issue #1934 — a declaration a source RBS synthesizer wrote from the project's own `.rb` is the project's, as a
  # `sig/` sidecar is (#735), but only while nothing bundled declares the class too.
  describe "#project_declared_class? over inline-synthesized declarations (issue #1934)" do
    let(:tmpdir) { Dir.mktmpdir("rigor-rbs-loader-inline-declared-spec-") }
    let(:shop_virtual) do
      ["virtual:rbs-inline:/app/lib/shop.rb",
       "class Shop\n  def label: (::Integer n) -> ::String\nend\n\nclass String\n  def yell: () -> ::String\nend\n"]
    end
    # The superclass makes the inline declaration the PRIMARY one, so `project_entry?` (which reads only the
    # primary) does not answer for the class and the `sig/` arm of `inline_only_entry?` has to.
    let(:split_virtual) do
      ["virtual:rbs-inline:/app/lib/split.rb",
       "class SplitBase\nend\n\nclass Split < SplitBase\n  def a: () -> ::Integer\nend\n"]
    end

    after { FileUtils.rm_rf(tmpdir) }

    it "counts a class only rbs-inline declares, and not a bundled class an inline file reopens" do
      loader = described_class.new(virtual_rbs: [shop_virtual])

      expect(loader.project_declared_class?("Shop")).to be(true)
      expect(loader.project_declared_class?("::Shop")).to be(true)
      expect(loader.project_declared_class?("String")).to be(false)
    end

    it "counts a class split between an inline declaration and the project's own sig/" do
      File.write(File.join(tmpdir, "split.rbs"), "class Split\n  def b: () -> ::String\nend\n")
      loader = described_class.new(signature_paths: [tmpdir], virtual_rbs: [split_virtual])

      expect(loader.project_declared_class?("Split")).to be(true)
    end

    it "answers false, without raising, for a declaration whose buffer it cannot attribute" do
      allow(described_class).to receive(:declaration_buffer_name).and_call_original
      allow(described_class).to receive(:declaration_buffer_name)
        .with(having_attributes(name: RBS::TypeName.parse("::Shop"))).and_return(nil)
      loader = described_class.new(virtual_rbs: [shop_virtual])

      expect(loader.project_declared_class?("Shop")).to be(false)
    end

    it "keeps a class with no inline or sig/ declaration outside the set" do
      loader = described_class.new(virtual_rbs: [shop_virtual])

      expect(loader.project_declared_class?("Integer")).to be(false)
    end
  end

  describe "virtual RBS collision quarantine (inline-synthesized vs sig/)" do
    # A project that ships BOTH hand-written `sig/` and rbs-inline comments on the same code declares the
    # same constants twice — the expected state mid-migration, not an authoring error (measured on herb).
    # `RBS::Environment#add_source` appends the source before inserting decls, so without the transactional
    # rescue in `.add_virtual_rbs` the mid-insert `DuplicatedDeclarationError` left a poisoned source behind
    # and `resolve_type_names` re-raised it outside every rescue: the WHOLE env collapsed to nil. These
    # specs pin the fix: the explicit `.rbs` wins, only the colliding virtual contribution is dropped, and
    # the drop is loud. The `sources`-based mechanics are the rbs 4.x shape.
    let(:tmpdir) { Dir.mktmpdir("rigor-rbs-loader-virtual-collision-spec-") }
    let(:colliding_virtual) do
      ["virtual:rbs-inline:/app/lib/m.rb", "module M\n  FOO: ::Integer\n  def self.only_inline: () -> ::Integer\nend\n"]
    end
    let(:clean_virtual) { ["virtual:rbs-inline:/app/lib/n.rb", "module N\n  BAR: ::Integer\nend\n"] }

    after { FileUtils.rm_rf(tmpdir) }

    before do
      skip "requires the sources-based RBS::Environment (rbs 4.x)" unless RBS::Environment.new.respond_to?(:sources)
      File.write(File.join(tmpdir, "m.rbs"), "module M\n  FOO: ::String\nend\n")
    end

    def build_loader(virtual_rbs)
      loader = described_class.new(signature_paths: [tmpdir], virtual_rbs: virtual_rbs)
      allow(loader).to receive(:warn)
      loader
    end

    it "keeps the env alive and drops only the colliding virtual contribution" do
      loader = build_loader([colliding_virtual, clean_virtual])
      env = loader.send(:env)
      expect(env).not_to be_nil
      expect(env.class_decls.keys.map(&:to_s)).to include("::Integer", "::M", "::N")
      buffer_names = env.buffers.map(&:name)
      expect(buffer_names).not_to include(colliding_virtual.first)
      expect(buffer_names).to include(clean_virtual.first)
    end

    it "lets the explicit sig declaration win for the colliding constant" do
      loader = build_loader([colliding_virtual])
      env = loader.send(:env)
      entry = env.constant_decls.find { |name, _| name.to_s == "::M::FOO" }&.last
      expect(entry).not_to be_nil
      expect(entry.decl.type.to_s).to eq("::String")
    end

    it "reports the dropped file via virtual_rbs_collision_quarantined, not the clean one" do
      loader = build_loader([colliding_virtual, clean_virtual])
      loader.send(:env)
      expect(loader.virtual_rbs_collision_quarantined).to eq([colliding_virtual.first])
    end

    it "does not report a parse-failed virtual entry as a collision" do
      loader = build_loader([["virtual:rbs-inline:/app/lib/broken.rb", "module {{{ not rbs"]])
      expect(loader.send(:env)).not_to be_nil
      expect(loader.virtual_rbs_collision_quarantined).to be_empty
      expect(loader.virtual_rbs_dropped.map { |name, reason, _| [name, reason] })
        .to eq([["virtual:rbs-inline:/app/lib/broken.rb", Rigor::Environment::InlineRbsDrops::UNPARSEABLE]])
    end

    # The banner reads the REPORTED drops ({#virtual_rbs_reported}), not every drop: a source that collides but loses
    # nothing is still dropped, and is not news.
    it "warns about the reported drops only, not a collision that lost nothing" do
      File.write(File.join(tmpdir, "mir.rbs"), "module M\n  FOO: ::Integer\nend\n")
      loader = described_class.new(signature_paths: [tmpdir],
                                   virtual_rbs: [["virtual:rbs-inline:/app/lib/b.rb",
                                                  "module M\n  FOO: ::Integer\nend\n"]])
      messages = []
      allow(loader).to receive(:warn) { |msg| messages << msg }
      loader.send(:env)
      expect(loader.virtual_rbs_dropped.map(&:first)).to eq(["virtual:rbs-inline:/app/lib/b.rb"])
      expect(loader.virtual_rbs_reported).to be_empty
      expect(messages.join).not_to include("b.rb")
    end

    it "warns once, naming the dropped source file" do
      loader = described_class.new(signature_paths: [tmpdir], virtual_rbs: [colliding_virtual, clean_virtual])
      messages = []
      allow(loader).to receive(:warn) { |msg| messages << msg }
      3.times { loader.send(:env) }
      collision_warnings = messages.select { |m| m.include?("dropped inline-RBS") }
      expect(collision_warnings.size).to eq(1)
      expect(collision_warnings.first).to include(Rigor::Environment::InlineRbsDrops.source_path(colliding_virtual.first))
      expect(collision_warnings.first).not_to include(Rigor::Environment::InlineRbsDrops.source_path(clean_virtual.first))
    end
  end

  # Issue #824 / ADR-32 WD13, replaced by #1075 / ADR-112 WD5 — the MEMBER-level sibling of the file-level
  # quarantine above. A method declared by both `sig/` and an inline annotation used to raise
  # `RBS::DuplicatedMethodDefinitionError` at definition-build time, taking the whole class to
  # `Dynamic[top]`. #824 let `sig/` win per member; #1075 compares the two instead: consistent declarations
  # merge to the more precise side, a contradiction keeps `sig/` and is reported as an error, and a pair
  # Rigor cannot rank keeps `sig/` and is reported at `:info`.
  describe "inline member against sig/ (issues #824, #1075)" do
    let(:tmpdir) { Dir.mktmpdir("rigor-rbs-loader-inline-member-spec-") }
    let(:sig_file) { File.join(tmpdir, "demo.rbs") }
    let(:virtual_name) { "virtual:rbs-inline:/app/lib/demo.rb" }
    let(:virtual_rbs) do
      [[virtual_name, <<~RBS]]
        class Demo
          def shared: (::Integer) -> ::String
          def only_inline: (::Integer) -> ::Integer
          def self.shared_singleton: () -> ::String
          attr_reader shared_attr: ::String
        end
      RBS
    end

    after { FileUtils.rm_rf(tmpdir) }

    before do
      File.write(sig_file, <<~RBS)
        class Demo
          def shared: (::String) -> ::Integer
          def only_sig: () -> ::String
          def self.shared_singleton: () -> ::Integer
          def shared_attr: () -> ::Integer
        end
      RBS
    end

    def build_loader(virtual = virtual_rbs, paths: [tmpdir])
      loader = described_class.new(signature_paths: paths, virtual_rbs: virtual)
      allow(loader).to receive(:warn)
      loader
    end

    # The rows `Environment.for_project` reports are derived with an `RbsProof`; without one nothing is
    # ever a contradiction (the environment build needs none).
    def records(loader)
      loader.member_consistency(proof: Rigor::Environment::MemberConsistency::RbsProof.new(loader))
    end

    def outcomes(loader)
      records(loader).map { |record| [record.method_name, record.outcome] }
    end

    def method_types(definition, name)
      definition.methods[name].method_types.map(&:to_s)
    end

    # ADR-32 WD13's reproduction: every shared member contradicts. The class still builds with the `sig/`
    # side, which is what #824 fixed, and the inline-only method still binds.
    it "keeps an inline method that sig/ does not declare, and binds sig/ on a contradiction" do
      definition = build_loader.instance_definition("Demo")
      expect(definition).not_to be_nil
      expect(definition.methods.keys).to include(:shared, :only_sig, :only_inline)
      expect(method_types(definition, :shared)).to eq(["(::String) -> ::Integer"])
      expect(method_types(definition, :only_inline)).to eq(["(::Integer) -> ::Integer"])
    end

    # The whole point of #824: before it, ONE duplicated member cost the class every other member.
    it "leaves the class buildable, so definition_build_failures stays empty" do
      loader = build_loader
      loader.instance_definition("Demo")
      loader.singleton_definition("Demo")
      expect(loader.definition_build_failures).to be_empty
    end

    it "matches the member kind: the singleton contradiction binds sig/ on the singleton side" do
      definition = build_loader.singleton_definition("Demo")
      expect(definition).not_to be_nil
      expect(method_types(definition, :shared_singleton)).to eq(["() -> ::Integer"])
    end

    # An `attr_reader foo` and a `def foo` are one method to `RBS::DefinitionBuilder`, so they collide —
    # the member key has to be the method name the attribute generates, not the attribute's own name.
    it "treats an inline attribute and a sig/ def of the same name as one member" do
      definition = build_loader.instance_definition("Demo")
      expect(method_types(definition, :shared_attr)).to eq(["() -> ::Integer"])
    end

    it "records each contradiction with the class, member, kind, the deciding position and both sources" do
      rows = records(build_loader)
      expect(rows.map { |r| [r.class_name, r.method_name, r.kind, r.outcome, r.signature_path, r.virtual_name] })
        .to eq(
          [
            ["Demo", :shared, :instance, :contradiction, sig_file, virtual_name],
            ["Demo", :shared_attr, :instance, :contradiction, sig_file, virtual_name],
            ["Demo", :shared_singleton, :singleton, :contradiction, sig_file, virtual_name]
          ]
        )
      shared = rows.first
      expect(shared.signature_line).to eq(2)
      expect(shared.detail).to include("parameter 1", "::String", "::Integer")
    end

    it "records nothing when the inline members do not overlap sig/" do
      virtual = [[virtual_name, "class Demo\n  def only_inline: () -> ::Integer\nend\n"]]
      loader = build_loader(virtual)
      expect(records(loader)).to be_empty
      expect(loader.instance_definition("Demo").methods[:only_inline]).not_to be_nil
    end

    it "records nothing for a project with no inline contribution at all" do
      expect(records(build_loader([]))).to be_empty
    end

    # Issue #2978 — a subordinate file (a gem's collection copy) still takes part in the #1075 rule: its `untyped`
    # `Bar#b` stands down to the more precise inline `b` before the file is planned, as an eager file's would.
    it "strips a subordinate file's member the inline side won before planning it" do
      gem_dir = File.join(tmpdir, "gem_sig")
      copy_dir = File.join(tmpdir, "copy")
      FileUtils.mkdir_p([gem_dir, copy_dir])
      File.write(File.join(gem_dir, "bar.rbs"), "class Bar\n  def a: () -> Integer\nend\n")
      File.write(File.join(copy_dir, "bar.rbs"), "class Bar\n  def b: () -> untyped\n  def c: () -> Integer\nend\n")
      loader = described_class.new(
        signature_paths: [gem_dir, copy_dir], subordinate_signature_paths: [copy_dir],
        virtual_rbs: [["virtual:rbs-inline:/app/lib/bar.rb", "class Bar\n  def b: () -> ::Integer\nend\n"]]
      )
      allow(loader).to receive(:warn)
      definition = loader.instance_definition("Bar")

      expect(definition).not_to be_nil
      expect(method_types(definition, :b)).to eq(["() -> ::Integer"])
      expect(definition.methods.keys).to include(:a, :c)
    end

    # Issue #2978 — a variable the gem's `sig/` declares binds the gem's type; one only the copy declares is kept.
    it "stands down a subordinate file's variables the gem's sig/ declares, and keeps the rest" do
      gem_dir = File.join(tmpdir, "gem_sig")
      copy_dir = File.join(tmpdir, "copy")
      FileUtils.mkdir_p([gem_dir, copy_dir])
      File.write(File.join(gem_dir, "bar.rbs"),
                 "class Bar\n  @x: String\n  self.@y: String\n  @@c: String\n  attr_reader r: String\nend\n")
      File.write(File.join(copy_dir, "bar.rbs"),
                 "class Bar\n  @x: Integer\n  @z: Integer\n  self.@y: Integer\n  @@c: Integer\n  @r: Integer\nend\n")
      loader = described_class.new(signature_paths: [gem_dir, copy_dir], subordinate_signature_paths: [copy_dir])
      allow(loader).to receive(:warn)
      instance = loader.instance_definition("Bar")
      singleton = loader.singleton_definition("Bar")
      types = ->(vars) { vars.transform_values { |var| var.type.to_s } }

      expect(types.call(instance.instance_variables)).to eq(
        :@x => "::String", :@z => "::Integer", :@r => "::String"
      )
      expect(types.call(singleton.instance_variables)).to eq(:@y => "::String")
      expect(types.call(instance.class_variables)).to eq(:@@c => "::String")
    end

    # `def x: ... | ...` is filed under `overloads`, not `originals`, so rbs composes it with an existing
    # declaration instead of raising — the one shape upstream sanctions for having both.
    it "keeps an overloading inline member, which rbs composes rather than duplicates" do
      virtual = [[virtual_name, "class Demo\n  def shared: (::Symbol) -> ::Integer | ...\nend\n"]]
      loader = build_loader(virtual)
      expect(records(loader)).to be_empty
      expect(method_types(loader.instance_definition("Demo"), :shared))
        .to eq(["(::Symbol) -> ::Integer", "(::String) -> ::Integer"])
    end

    # The answer must not depend on cache state: the derivation reads the loader's own inputs, never the
    # built environment, so a loader that has never built one answers identically.
    it "answers without building the environment when no proof is asked for" do
      loader = build_loader
      expect(loader.member_consistency.map(&:method_name)).to eq(%i[shared shared_attr shared_singleton])
      expect(loader.instance_variable_get(:@state)[:env_loaded]).to be_nil
    end

    # The environment build decides without a proof. A proof may turn an undecided row into a
    # contradiction, but both keep the `.rbs` member, so which declaration binds must not move with it.
    it "strips the same members with and without a proof" do
      loader = build_loader
      files = described_class.project_sig_files([tmpdir])
      proof = Rigor::Environment::MemberConsistency::RbsProof.new(loader)
      plain = described_class.member_consistency_for(files, virtual_rbs)
      proven = described_class.member_consistency_for(files, virtual_rbs, proof: proof)
      expect(proven.inline_standdowns).to eq(plain.inline_standdowns)
      expect(proven.signature_standdowns).to eq(plain.signature_standdowns)
      expect(plain.records.map(&:outcome).uniq).to eq([:undecided])
      expect(proven.records.map(&:outcome).uniq).to eq([:contradiction])
    end

    # Nesting is what makes the two sides comparable at all: the writer emits `module Outer\n class Inner`
    # while `sig/` may spell the same class `class Outer::Inner`.
    it "matches a nested inline declaration against a qualified sig/ one" do
      File.write(sig_file, "module Outer\nend\n\nclass Outer::Inner\n  def shared: () -> ::Integer\nend\n")
      virtual = [[virtual_name, "module Outer\n  class Inner\n    def shared: () -> ::String\n  end\nend\n"]]
      loader = build_loader(virtual)
      expect(outcomes(loader)).to eq([%i[shared contradiction]])
      expect(method_types(loader.instance_definition("Outer::Inner"), :shared)).to eq(["() -> ::Integer"])
    end

    describe "consistent declarations (ADR-112 WD5)" do
      def loader_for(sig_body, inline_body)
        File.write(sig_file, "class Demo\n#{sig_body}\nend\n")
        build_loader([[virtual_name, "class Demo\n#{inline_body}\nend\n"]])
      end

      # The issue's own example: the inline refinement used to vanish behind `sig/` with only an `:info`.
      it "merges `String` in sig/ and `non-empty-string` inline to the refinement, silently" do
        loader = loader_for("  def name: () -> ::String",
                            "  %a{rigor:v1:return: non-empty-string}\n  def name: () -> ::String")
        expect(outcomes(loader)).to eq([%i[name inline]])
        method = loader.instance_method(class_name: "Demo", method_name: :name)
        expect(method.annotations.map(&:string)).to include("rigor:v1:return: non-empty-string")
        expect(loader.definition_build_failures).to be_empty
      end

      it "merges a narrower inline parameter type to the inline side" do
        loader = loader_for("  def order: (::Symbol dir) -> void", "  def order: (:asc | :desc dir) -> void")
        expect(outcomes(loader)).to eq([%i[order inline]])
        expect(method_types(loader.instance_definition("Demo"), :order)).to eq(["(:asc | :desc dir) -> void"])
      end

      it "keeps sig/ when sig/ is the more precise side" do
        loader = loader_for("  def name: () -> ::String", "  def name: () -> untyped")
        expect(outcomes(loader)).to eq([%i[name signature]])
        expect(method_types(loader.instance_definition("Demo"), :name)).to eq(["() -> ::String"])
      end

      # ADR-93's herb case: a migrating project's `sig/` reads `-> untyped` beside an inline `-> void`.
      # RBS defines the two as the same top type, so neither is more precise and sig/ keeps binding.
      it "treats `untyped` in sig/ beside `void` inline as equal, and stays quiet" do
        loader = loader_for("  def run: (untyped x) -> untyped", "  def run: (untyped x) -> void")
        expect(outcomes(loader)).to eq([%i[run equal]])
        expect(method_types(loader.instance_definition("Demo"), :run)).to eq(["(untyped x) -> untyped"])
      end

      it "treats identical declarations as equal (sig-gen writing an inline member into sig/)" do
        loader = loader_for("  def name: (::Integer) -> ::String", "  def name: (Integer) -> String")
        expect(outcomes(loader)).to eq([%i[name equal]])
      end

      it "reads each side more precise in a different position as undecided and keeps sig/" do
        loader = loader_for("  def name: (untyped) -> ::String", "  def name: (::Integer) -> untyped")
        expect(outcomes(loader)).to eq([%i[name undecided]])
        expect(method_types(loader.instance_definition("Demo"), :name)).to eq(["(untyped) -> ::String"])
      end

      # rbs-inline's skeleton for a def nobody annotated (ADR-93 WD6): there is no inline author to disagree.
      it "binds sig/ silently against an inferred-signature skeleton" do
        loader = loader_for("  def name: (::Integer) -> ::String",
                            "  %a{rigor:v1:inferred-return}\n  %a{rigor:v1:inferred-signature}\n  " \
                            "def name: (untyped a, untyped b) -> untyped")
        expect(outcomes(loader)).to eq([%i[name signature]])
      end
    end

    describe "what Rigor cannot rank stays undecided, never a contradiction" do
      def outcome_for(sig_body, inline_body)
        File.write(sig_file, "class Demo\n#{sig_body}\nend\n")
        outcomes(build_loader([[virtual_name, "class Demo\n#{inline_body}\nend\n"]]))
      end

      # A project `sig/` routinely omits a superclass (`class Admin` for Ruby's `Admin < User`), so two
      # classes the project declares are never proven disjoint, whatever their RBS says.
      it "does not prove two project classes disjoint, even when their RBS is unrelated" do
        File.write(File.join(tmpdir, "types.rbs"), "class Alpha\nend\nclass Beta\nend\nclass Gamma < Alpha\nend\n")
        expect(outcome_for("  def x: () -> ::Alpha", "  def x: () -> ::Beta")).to eq([%i[x undecided]])
        expect(outcome_for("  def x: () -> ::Alpha", "  def x: () -> ::Gamma")).to eq([%i[x undecided]])
      end

      # `Point = Struct.new(...)`, `Data.define` and `Class.new(Base)` constants have no superclass in RBS.
      it "does not prove a project class disjoint from the core class it is built from" do
        File.write(File.join(tmpdir, "types.rbs"), "class Point\nend\nclass Coord\nend\n")
        expect(outcome_for("  def p: () -> ::Struct[untyped]", "  def p: () -> ::Point")).to eq([%i[p undecided]])
        expect(outcome_for("  def c: () -> ::Data", "  def c: () -> ::Coord")).to eq([%i[c undecided]])
      end

      # A relative name may be a class the project defines only in Ruby (`String` inside `module App` may
      # be `App::String`); telling would take a scan of the run's files, so only `::String` proves.
      it "does not prove through a relative class name, however core it looks" do
        expect(outcome_for("  def x: () -> String", "  def x: () -> Integer")).to eq([%i[x undecided]])
        expect(outcome_for("  def x: () -> ::String", "  def x: () -> ::Integer")).to eq([%i[x contradiction]])
      end

      # Where rbs's ancestry disagrees with Ruby's the proof must not trust it: `Tempfile.new` is a
      # `Delegator` and `Random.new` a `Random::Base`, though rbs 4.2 places neither there
      # (`RbsProof::UNRELIABLE_ANCESTRY`; `member_consistency_ancestry_guard_spec.rb` keeps the list whole).
      it "does not prove disjointness from an RBS ancestry Ruby contradicts" do
        verdict = lambda do |sig_type, inline_type|
          File.write(sig_file, "class Demo\n  def f: () -> #{sig_type}\nend\n")
          inline = "class Demo\n  def f: () -> #{inline_type}\nend\n"
          outcomes(described_class.new(signature_paths: [tmpdir], libraries: %w[tempfile delegate],
                                       virtual_rbs: [[virtual_name, inline]]))
        end
        expect(verdict.call("::Delegator", "::Tempfile")).to eq([%i[f undecided]])
        expect(verdict.call("::Random::Base", "::Random")).to eq([%i[f undecided]])
      end

      # Issue #4239 — two names Ruby binds to one class are not two unrelated classes, though RBS declares each
      # on its own (`RbsProof::ALIASED_NAMES`, and any two names under `Errno::`). Before, each pair below was a
      # `rbs.contradicting-signature` error on a pair of declarations that agree.
      it "does not prove two names of one class disjoint" do
        verdict = lambda do |sig_type, inline_type, libraries|
          File.write(sig_file, "class Demo\n  def f: () -> #{sig_type}\nend\n")
          inline = "class Demo\n  def f: () -> #{inline_type}\nend\n"
          outcomes(described_class.new(signature_paths: [tmpdir], libraries: libraries,
                                       virtual_rbs: [[virtual_name, inline]]))
        end
        expect(verdict.call("::Errno::EAGAIN", "::Errno::EWOULDBLOCK", [])).to eq([%i[f undecided]])
        expect(verdict.call("::Net::HTTPServerException", "::Net::HTTPClientException", %w[net-http]))
          .to eq([%i[f undecided]])
        expect(verdict.call("::OpenSSL::PKey::RSAError", "::OpenSSL::PKey::DHError", %w[openssl]))
          .to eq([%i[f undecided]])
        expect(verdict.call("::JSON::State", "::JSON::Ext::Generator::State", %w[json])).to eq([%i[f undecided]])
        # An Errno class against a class outside Errno is still two classes.
        expect(verdict.call("::Errno::EAGAIN", "::Integer", [])).to eq([%i[f contradiction]])
      end

      # A referenced name no RBS declares gets a stub class so the environment still builds; a stub
      # has no known superclass, so it proves nothing.
      it "does not prove a class RBS does not declare disjoint from anything" do
        expect(outcome_for("  def x: () -> ::String", "  def x: () -> ::NotDeclaredAnywhere"))
          .to eq([%i[x undecided]])
      end

      # rbs declares `Tempfile < File`; the `tempfile` library defines `Tempfile < Delegator`. The answer
      # must be the RBS one whether or not the analyzer process has required `tempfile`.
      it "reads Tempfile against File and Object from RBS, whatever the process has loaded" do
        loader_for = lambda do |sig_type|
          File.write(sig_file, "class Demo\n  def f: () -> #{sig_type}\nend\n")
          described_class.new(signature_paths: [tmpdir], libraries: ["tempfile"],
                              virtual_rbs: [[virtual_name, "class Demo\n  def f: () -> ::Tempfile\nend\n"]])
        end
        verdicts = lambda do
          %w[::File ::Object].map { |type| outcomes(loader_for.call(type)) }
        end
        hide_const("Tempfile") if defined?(Tempfile)
        without = verdicts.call
        require "tempfile"
        with = verdicts.call
        expect(without).to eq([[%i[f undecided]], [%i[f undecided]]])
        expect(with).to eq(without)
      end

      it "does not compare through a type alias" do
        expect(outcome_for("  type t = ::Integer\n  def x: () -> t", "  def x: () -> ::String"))
          .to eq([%i[x undecided]])
      end

      it "reads a different overload count as undecided" do
        expect(outcome_for("  def x: (::Integer) -> ::String | (::String) -> ::String",
                           "  def x: (::Integer) -> ::String")).to eq([%i[x undecided]])
      end

      it "reads overlapping parameter lists of different shapes as undecided" do
        expect(outcome_for("  def x: (::Integer, ?::Integer) -> void", "  def x: (::Integer) -> void"))
          .to eq([%i[x undecided]])
      end
    end

    # PR #1428 review: shapes that once read as contradictions on correct or compatible pairs. A
    # contradiction must be PROVEN — no value, and no call, satisfies both sides — so each of these stays
    # undecided (sig/ binds, the WD12 `:info`) or merges; none reports an error.
    describe "shapes that are not proven contradictions" do
      def outcome_for(sig_body, inline_body, sig_prefix: "class Demo\n", inline_prefix: "class Demo\n",
                      suffix: "end\n")
        File.write(sig_file, "#{sig_prefix}#{sig_body}\n#{suffix}")
        outcomes(build_loader([[virtual_name, "#{inline_prefix}#{inline_body}\n#{suffix}"]]))
      end

      it "pairs reordered overloads by correspondence, not by position" do
        expect(outcome_for("  def m: (::Integer) -> ::Integer | (::String) -> ::String",
                           "  def m: (::String) -> ::String | (::Integer) -> ::Integer")).to eq([%i[m equal]])
        expect(outcome_for("  def m: (::Integer) -> ::Integer | (::Integer, ::Integer) -> ::Integer",
                           "  def m: (::Integer, ::Integer) -> ::Integer | (::Integer) -> ::Integer"))
          .to eq([%i[m equal]])
      end

      it "leaves overloads that do not pair one to one undecided" do
        expect(outcome_for("  def m: (::Integer) -> ::String | (::String) -> ::String",
                           "  def m: (::Symbol) -> ::String | (::Float) -> ::String")).to eq([%i[m undecided]])
      end

      it "never proves disjointness through a module" do
        expect(outcome_for("  def m: () -> ::Comparable", "  def m: () -> ::Enumerable[untyped]"))
          .to eq([%i[m undecided]])
        # A String subclass may include Enumerable, so the two can share a value.
        expect(outcome_for("  def m: () -> ::String", "  def m: () -> ::Enumerable[untyped]"))
          .to eq([%i[m undecided]])
      end

      it "reads `TrueClass` as a refinement of `bool`, not a contradiction" do
        expect(outcome_for("  def m: () -> bool", "  def m: () -> ::TrueClass")).to eq([%i[m inline]])
        expect(outcome_for("  def m: () -> bool", "  def m: () -> (true | false)")).to eq([%i[m equal]])
      end

      it "does not read two element types of one container as disjoint (an empty Array is both)" do
        expect(outcome_for("  def m: () -> ::Array[::Integer]", "  def m: () -> ::Array[::String]"))
          .to eq([%i[m undecided]])
      end

      # `Data` inside `module App` is `App::Data` when the project declares one, not core `::Data`.
      it "does not read a relative name the project may shadow as its top-level namesake" do
        prefix = "module App\n  class Data < ::Hash[::Symbol, untyped]\n  end\n\n  class Box\n"
        expect(outcome_for("    def payload: () -> Data", "    def payload: () -> Hash[Symbol, untyped]",
                           sig_prefix: prefix, inline_prefix: "module App\n  class Box\n",
                           suffix: "  end\nend\n")).to eq([%i[payload undecided]])
      end

      it "leaves a keyword against a positional Hash, or against a rest, undecided" do
        expect(outcome_for("  def m: (foo: ::Integer) -> void", "  def m: (::Hash[::Symbol, untyped] opts) -> void"))
          .to eq([%i[m undecided]])
        expect(outcome_for("  def m: (foo: ::Integer) -> void", "  def m: (*untyped) -> void"))
          .to eq([%i[m undecided]])
      end

      # A call that leaves the position empty satisfies both sides.
      it "never contradicts in a position a call may leave empty" do
        expect(outcome_for("  def m: (?::Integer) -> void", "  def m: (?::String) -> void")).to eq([%i[m undecided]])
        expect(outcome_for("  def m: (*::Integer) -> void", "  def m: (*::String) -> void")).to eq([%i[m undecided]])
        expect(outcome_for("  def m: (?foo: ::Integer) -> void", "  def m: (?foo: ::String) -> void"))
          .to eq([%i[m undecided]])
        expect(outcome_for("  def m: () ?{ (::Integer) -> void } -> void",
                           "  def m: () ?{ (::String) -> void } -> void"))
          .to eq([%i[m undecided]])
      end

      it "still contradicts in a required keyword" do
        expect(outcome_for("  def m: (foo: ::Integer) -> void", "  def m: (foo: ::String) -> void"))
          .to eq([%i[m contradiction]])
      end

      # A body that never yields, or an untyped block, satisfies both sides.
      it "never contradicts in a required block's positions" do
        expect(outcome_for("  def m: () { (::Integer) -> void } -> void", "  def m: () { (::String) -> void } -> void"))
          .to eq([%i[m undecided]])
      end

      # p7 of the round-3 review: `App::Set < Array` exists only in Ruby. The verdict may not depend on
      # whether the run's files include it, so a relative `Set` never proves anything.
      it "does not prove through a relative name the project may define only in Ruby" do
        File.write(sig_file, "module App\n  class Box\n    def items: () -> Set[Integer]\n  end\nend\n")
        virtual = [[virtual_name, "module App\n  class Box\n    def items: () -> Array[Integer]\n  end\nend\n"]]
        expect(outcomes(build_loader(virtual))).to eq([%i[items undecided]])
      end

      it "never contradicts a block by its parameter count" do
        expect(outcome_for("  def m: () { (::Integer) -> void } -> void",
                           "  def m: () { (::Integer, ::Integer) -> void } -> void")).to eq([%i[m undecided]])
      end
    end

    # ADR-32 WD12 — the inline side may bind only when nothing the `.rbs` member said is lost.
    describe "an inline member that is more precise but cannot replace the sig/ member" do
      it "keeps sig/ when the sig/ member carries an RBS::Extended annotation the inline one lacks" do
        File.write(sig_file, "class Demo\n  %a{rigor:v1:predicate-if-true value is String}\n  " \
                             "def self.str?: (untyped value) -> bool\nend\n")
        loader = build_loader([[virtual_name, "class Demo\n  def self.str?: (::Object value) -> bool\nend\n"]])
        expect(outcomes(loader)).to eq([%i[str? undecided]])
        method = loader.singleton_method(class_name: "Demo", method_name: :str?)
        expect(method.annotations.map(&:string)).to include("rigor:v1:predicate-if-true value is String")
      end

      it "keeps sig/ when the two declare different visibility" do
        File.write(sig_file, "class Demo\n  private def secret: (untyped x) -> ::Integer\nend\n")
        loader = build_loader([[virtual_name, "class Demo\n  def secret: (::Integer x) -> ::Integer\nend\n"]])
        expect(outcomes(loader)).to eq([%i[secret undecided]])
        expect(method_types(loader.instance_definition("Demo"), :secret)).to eq(["(untyped x) -> ::Integer"])
      end

      it "still binds the inline side when the annotation is on both" do
        annotation = "  %a{rigor:v1:predicate-if-true value is String}\n"
        File.write(sig_file, "class Demo\n#{annotation}  def self.str?: (untyped value) -> bool\nend\n")
        loader = build_loader([[virtual_name,
                                "class Demo\n#{annotation}  def self.str?: (::Object value) -> bool\nend\n"]])
        expect(outcomes(loader)).to eq([%i[str? inline]])
      end
    end

    describe "contradictions beyond a single type position" do
      def outcome_for(sig_body, inline_body)
        File.write(sig_file, "class Demo\n#{sig_body}\nend\n")
        records(build_loader([[virtual_name, "class Demo\n#{inline_body}\nend\n"]]))
      end

      it "reports disjoint positional arity" do
        records = outcome_for("  def x: () -> void", "  def x: (::Integer) -> void")
        expect(records.map(&:outcome)).to eq([:contradiction])
        expect(records.first.detail).to include("0", "1", "positional")
      end

      it "reports a keyword one side requires and the other cannot accept" do
        records = outcome_for("  def x: (name: ::String) -> void", "  def x: () -> void")
        expect(records.map(&:outcome)).to eq([:contradiction])
        expect(records.first.detail).to include("`name:`")
      end
    end

    # rbs-extended.md: "an annotation whose refinement exceeds the ordinary RBS contract is a conflict".
    describe "a refinement outside its own declared type" do
      it "records the inline member whose return refinement its declared return does not accept" do
        virtual = [[virtual_name,
                    "class Demo\n  %a{rigor:v1:return: positive-int}\n  def label: () -> ::String\nend\n"]]
        rows = records(build_loader(virtual, paths: []))
        expect(rows.map { |r| [r.method_name, r.outcome, r.virtual_name, r.signature_path] })
          .to eq([[:label, :refinement, virtual_name, nil]])
        expect(rows.first.detail).to include("rigor:v1:return:", "::String")
      end

      it "records a sig/ member that overlaps an inline one, at its own line" do
        File.write(sig_file,
                   "class Demo\n  %a{rigor:v1:param: n is non-empty-string}\n  def x: (::Integer n) -> void\nend\n")
        virtual = [[virtual_name, "class Demo\n  def x: (::Integer n) -> void\nend\n"]]
        refinement = records(build_loader(virtual)).find { |r| r.outcome == :refinement }
        expect(refinement).to have_attributes(signature_path: sig_file, signature_line: 3, virtual_name: nil)
        expect(refinement.detail).to include("rigor:v1:param: n")
      end

      # `RBS::Definition::Method#annotations` does not carry an overload's own annotations, so call sites
      # never honour one; the rule does not enforce it either.
      it "ignores a refinement scoped to one overload" do
        virtual = [[virtual_name, "class Demo\n  def m: %a{rigor:v1:param: v positive-int} (::Integer v) -> void " \
                                  "| (::String v) -> void\nend\n"]]
        expect(records(build_loader(virtual, paths: []))).to be_empty
      end

      it "stays quiet for a member-level refinement that fits one of its overloads" do
        virtual = [[virtual_name, "class Demo\n  %a{rigor:v1:param: v positive-int}\n  " \
                                  "def m: (::Integer v) -> void | (::String v) -> void\nend\n"]]
        expect(records(build_loader(virtual, paths: []))).to be_empty
      end

      it "stays quiet for a refinement inside its declared type" do
        virtual = [[virtual_name,
                    "class Demo\n  %a{rigor:v1:return: non-empty-string}\n  def label: () -> ::String\nend\n"]]
        expect(records(build_loader(virtual, paths: []))).to be_empty
      end
    end
  end

  # Issue #2440 — the documented rbs-inline workflow commits `rbs-inline --output`'s RBS under `sig/`, and
  # the auto-wired reader synthesizes the same declarations again. rbs 4.2 raises
  # `InstanceVariableDuplicationError` for two `@x` declarations in one class even when the types agree
  # (`ClassInstanceVariableDuplicationError` for `self.@x`), so the consistency rule keys variables too.
  describe "inline instance variable against sig/ (issue #2440)" do
    let(:tmpdir) { Dir.mktmpdir("rigor-rbs-loader-inline-ivar-spec-") }
    let(:sig_file) { File.join(tmpdir, "greeter.rbs") }
    let(:virtual_name) { "virtual:rbs-inline:/app/lib/greeter.rb" }

    after { FileUtils.rm_rf(tmpdir) }

    def build_loader(sig, inline)
      File.write(sig_file, sig)
      loader = described_class.new(signature_paths: [tmpdir], virtual_rbs: [[virtual_name, inline]])
      allow(loader).to receive(:warn)
      loader
    end

    def build_both(loader, class_name = "Greeter")
      loader.instance_definition(class_name)
      loader.singleton_definition(class_name)
      loader.definition_build_failures
    end

    def rows(loader)
      loader.member_consistency(proof: Rigor::Environment::MemberConsistency::RbsProof.new(loader))
            .map { |r| [r.class_name, r.method_name, r.kind, r.outcome] }
    end

    it "builds a class whose @x both sides declare with the same type, and reports nothing" do
      loader = build_loader("class Greeter\n  @name: String\n  def greet: () -> String\nend\n",
                            "class Greeter\n  @name: String\n  def greet: () -> String\nend\n")
      expect(build_both(loader)).to be_empty
      expect(loader.instance_definition("Greeter").instance_variables[:@name].type.to_s).to eq("::String")
      expect(rows(loader).map(&:last)).to all(eq(:equal))
    end

    it "builds a class whose self.@x both sides declare" do
      loader = build_loader("class Greeter\n  self.@count: Integer\nend\n",
                            "class Greeter\n  self.@count: Integer\nend\n")
      expect(build_both(loader)).to be_empty
      expect(rows(loader)).to eq([["Greeter", :@count, :class_instance_variable, :equal]])
    end

    it "binds sig/'s type for a differing @x and records one undecided row, never a contradiction" do
      loader = build_loader("class Greeter\n  @name: ::String\nend\n", "class Greeter\n  @name: ::Integer\nend\n")
      expect(build_both(loader)).to be_empty
      expect(loader.instance_definition("Greeter").instance_variables[:@name].type.to_s).to eq("::String")
      expect(rows(loader)).to eq([["Greeter", :@name, :instance_variable, :undecided]])
    end

    # Guard: `@@x` takes no part in the rule (rbs accepts a duplicate), and an `attr_reader` beside an
    # inline `@x` is not the same member; both stay as they were.
    it "leaves a duplicated @@x and an attr_reader beside @x alone (guard)" do
      loader = build_loader("class Greeter\n  @@registry: Array[String]\n  attr_reader tag: String\nend\n",
                            "class Greeter\n  @@registry: Array[String]\n  @tag: String\nend\n")
      expect(build_both(loader)).to be_empty
      expect(rows(loader)).to be_empty
      definition = loader.instance_definition("Greeter")
      expect(definition.methods.keys).to include(:tag)
      expect(definition.instance_variables.keys).to include(:@tag)
    end

    # The rule reconciles a `.rbs` against an inline source only; two `.rbs` files still collide, and the
    # failure names both of them although the error carries one location.
    it "still fails two .rbs files declaring one @x, naming both files" do
      File.write(File.join(tmpdir, "other.rbs"), "class Greeter\n  @name: String\nend\n")
      loader = build_loader("class Greeter\n  @name: String\nend\n", "")
      failure = build_both(loader).first
      expect(failure[1]).to eq("RBS::InstanceVariableDuplicationError")
      expect(failure[3]).to contain_exactly(sig_file, File.join(tmpdir, "other.rbs"))
    end

    # Guard: `@x` and `self.@x` are different variables to rbs, so a sig/ one and an inline other both stay.
    it "keeps a sig/ @x beside an inline self.@x of the same name (guard)" do
      loader = build_loader("class Greeter\n  @count: String\nend\n", "class Greeter\n  self.@count: Integer\nend\n")
      expect(build_both(loader)).to be_empty
      expect(rows(loader)).to be_empty
    end

    # Guard: the key is the class's full name, so `A::Greeter` inline is not `Greeter` in sig/.
    it "does not pair a same-named class in another namespace (guard)" do
      loader = build_loader("class Greeter\n  @name: String\nend\n",
                            "module A\n  class Greeter\n    @name: Integer\n  end\nend\n")
      expect(build_both(loader)).to be_empty
      expect(rows(loader)).to be_empty
      expect(loader.instance_definition("A::Greeter").instance_variables[:@name].type.to_s).to eq("::Integer")
    end

    # rbs counts a module's variables once per declaration of the class that mixes it in, so the same
    # `include` in sig/ and inline failed the class with `... in ::Helper` (the reviewer's f3noself / f5).
    it "stands an identical inline include, extend or prepend down" do
      loader = build_loader(
        "module Inc\n  @a: String\nend\nmodule Ext\n  @b: String\nend\nmodule Pre\n  @c: String\nend\n" \
        "class Ctl\n  include Inc\n  extend Ext\n  prepend Pre\nend\n",
        "class Ctl\n  include Inc\n  extend Ext\n  prepend Pre\n  def go: () -> String\nend\n"
      )
      expect(build_both(loader, "Ctl")).to be_empty
      expect(rows(loader)).to eq(
        [["Ctl", :"Ctl|Ext", :extend, :equal], ["Ctl", :"Ctl|Inc", :include, :equal],
         ["Ctl", :"Ctl|Pre", :prepend, :equal]]
      )
      expect(loader.instance_definition("Ctl").methods.keys).to include(:go)
    end

    # Issue #3944 — the same resolved module with different type arguments is one mixin: the pair is
    # undecided (the arguments differ, so no comparison can judge them equal), `sig/` binds, the
    # inline mixin stands down at `:info`, and the class builds instead of failing with an
    # instance-variable duplication from counting the module's variables twice.
    it "stands down an inline mixin of the same module with different type arguments (#3944)" do
      loader = build_loader("module Box[T]\n  @content: T\nend\nclass Ctl\n  include Box[String]\nend\n",
                            "class Ctl\n  include Box[Integer]\nend\n")
      expect(build_both(loader, "Ctl")).to be_empty
      expect(rows(loader)).to eq([["Ctl", :"Ctl|Box[String]", :include, :undecided]])
      expect(loader.instance_definition("Ctl")).not_to be_nil
    end

    # Review round 1 (S1): one written spelling of two modules — a recorded `Box[String]`
    # standdown must not strip another file's `Other::Box[Integer]`, whose `other_method`
    # would silently vanish from the definition.
    it "does not stand down a different module sharing the mixin spelling (#3944 review)" do
      File.write(sig_file,
                 "module Box[T]\n  @content: T\nend\n" \
                 "module Other\n  module Box[T]\n    @other_content: T\n    " \
                 "def other_method: () -> String\n  end\nend\n" \
                 "class Ctl\n  include Box[String]\nend\n")
      loader = described_class.new(
        signature_paths: [tmpdir],
        virtual_rbs: [[virtual_name, "class Ctl\n  include Box[String]\nend\n"],
                      ["virtual:rbs-inline:/app/lib/other.rb",
                       "use Other::Box\n\nclass Ctl\n  include Box[Integer]\nend\n"]]
      )
      allow(loader).to receive(:warn)
      expect(build_both(loader, "Ctl")).to be_empty
      expect(loader.instance_definition("Ctl").ancestors.ancestors.map { |a| a.name.to_s }).to include("::Other::Box")
    end

    # Review round 1 (M1): nested type arguments are still one mixin — the `[…]` suffix
    # strip must cross inner brackets (`Box[Array[String]]` against `Box[Array[Integer]]`).
    it "stands down an inline mixin whose differing arguments nest (#3944 review)" do
      loader = build_loader("module Box[T]\n  @content: T\nend\nclass Ctl\n  include Box[Array[String]]\nend\n",
                            "class Ctl\n  include Box[Array[Integer]]\nend\n")
      expect(build_both(loader, "Ctl")).to be_empty
      expect(rows(loader)).to eq([["Ctl", :"Ctl|Box[Array[String]]", :include, :undecided]])
    end

    # Review round 1 (M2): under one set of `use` clauses, an argument respelled to the same
    # module (`Box[Entry]` against `Box[::Ledger::Entry]`) is one mixin, not a mismatch —
    # the pair is equal and stands down silently at `:info`-free `:equal`.
    it "reads respelled-but-equal mixin arguments as equal under shared clauses (#3944 review)" do
      loader = build_loader("use Ledger::Entry\n\nmodule Ledger\n  module Entry\n    @x: String\n  end\nend\n" \
                            "module Box[T]\n  @content: T\nend\nclass Book\n  include Box[Entry]\nend\n",
                            "use Ledger::Entry\n\nclass Book\n  include Box[::Ledger::Entry]\nend\n")
      expect(build_both(loader, "Book")).to be_empty
      expect(rows(loader)).to eq([["Book", :"Book|Box[::Ledger::Entry]", :include, :equal]])
    end

    # Review round 1 (M4): an asymmetric pair recorded under the canonical inline key must
    # not let the argument-mismatched pairing take the same `sig/` entry again — one row
    # per inline member per `sig/` entry, not two.
    it "reports an asymmetric-and-argument-mismatched member once (#3944 review)" do
      loader = build_loader("use Z::*\n\nmodule Z\n  module Dummy\n  end\n  " \
                            "module Box[T]\n    @content: T\n  end\nend\n" \
                            "class Book\n  include ::Z::Box[Entry]\nend\n",
                            "class Book\n  include ::Z::Box[Integer]\nend\n")
      expect(build_both(loader, "Book")).to be_empty
      expect(rows(loader)).to eq([["Book", :"Book|::Z::Box[Integer]", :include, :undecided]])
    end

    # Review round 2 — the both-uncertain fallback must not pair an unrelated mixin of the
    # same class when the member already paired its real twin asymmetrically: the fallback
    # entry's module must be one the member's name may read as.
    it "does not double-report a member behind an unrelated fallback twin (#3944 review)" do
      skip "requires the sources-based RBS::Environment (rbs 4.x)" unless RBS::Environment.new.respond_to?(:sources)

      loader = build_loader(
        "module Box[T]\n  @content: T\nend\nmodule Extra\n  @extra: String\nend\n" \
        "class Book\n  include ::Box[String]\n  include Extra\nend\n",
        "use Z::*\n\nclass Book\n  include ::Box[String]\n  include Box[String]\nend\n"
      )
      expect(build_both(loader, "Book")).to be_empty
      expect(rows(loader)).to eq([["Book", :"Book|::Box[String]", :include, :undecided]])
    end

    # The reviewer's g1 / g1b: `include M` inside `module A; class C` resolves `M` through `A` (to `A::M`),
    # inside `class A::C` it does not (to `::M`). Different mixins, so both stay and `A::C` keeps both.
    # Review round 3 — one uncertain inline member family, two rows against two distinct
    # sig/ entries: the asymmetric pair stands down under the sig key, the second member
    # under its own key via the both-uncertain fallback (forced undecided, since the
    # fallback's inline side reads nil by construction).
    it "reports two uncertain includes against two distinct sig entries (#3944 review)" do
      loader = build_loader(
        "module Z\n  module Entry\n  end\nend\n" \
        "class Book\n  include ::Z::Entry\n  include Z::Entry\nend\n",
        "use Z::*\n\nclass Book\n  include Entry\n  include Entry\nend\n"
      )
      expect(build_both(loader, "Book")).to be_empty
      expect(rows(loader)).to eq([
                                   ["Book", :"Book|::Z::Entry", :include, :undecided],
                                   ["Book", :"Book|Entry", :include, :undecided]
                                 ])
    end

    # Review round 3 — a both-uncertain fallback pair verdicts undecided, never the
    # same-clauses as-written :equal: the two sig entries are genuinely different
    # modules, and the fallback member must report its drop.
    it "verdicts a same-clauses fallback pair undecided, not equal (#3944 review)" do
      loader = build_loader(
        "use Z::*\n\nmodule Z\n  module Dummy\n  end\nend\n" \
        "module A\n  module Entry\n    @x: Integer\n  end\n" \
        "module A\n  module Entry\n    @y: String\n  end\nend\n" \
        "class C\n    include A::Entry\n  end\nend\n",
        "use Z::*\n\nclass A::C\n  include ::A::Entry\n  include A::Entry\nend\n"
      )
      expect(build_both(loader, "A::C")).to be_empty
      expect(rows(loader)).to eq([
                                   ["A::C", :"A/C|::A::Entry", :include, :undecided],
                                   ["A::C", :"A::C|A::Entry", :include, :undecided]
                                 ])
    end

    it "keeps an inline include whose lexical nesting differs from sig/'s (g1b)" do
      loader = build_loader("module M\nend\nmodule A\n  module M\n  end\nend\nclass A::C\n  include M\nend\n",
                            "module A\n  class C\n    include M\n  end\nend\n")
      expect(rows(loader)).to be_empty
      expect(loader.instance_definition("A::C").ancestors.ancestors.map { |a| a.name.to_s })
        .to include("::A::M", "::M")
    end

    # `::M` and `M` are different spellings, so they never pair, even in the same nesting (g1, D12).
    it "keeps an inline include spelled without the leading :: that sig/ writes (g1)" do
      loader = build_loader("module M\nend\nclass C\n  include ::M\nend\n", "class C\n  include M\nend\n")
      expect(rows(loader)).to be_empty
    end

    # rbs 4.4.0 stopped reporting a module mixed in more than once as a duplicate of its own variable: one
    # declaration counts once, however often the class reaches it.
    def rbs_counts_one_declaration_once?
      Gem::Version.new(RBS::VERSION) >= Gem::Version.new("4.4")
    end

    it "carries the mixin count when the class mixes the variable's owner in twice in one declaration (g_mx1)" do
      loader = build_loader("module Helper\n  @user: String\nend\nclass Ctl\n  include Helper\n  include Helper\nend\n",
                            "")
      failures = build_both(loader, "Ctl")
      if rbs_counts_one_declaration_once?
        expect(failures).to be_empty
        expect(loader.instance_definition("Ctl").instance_variables[:@user].type.to_s).to eq("::String")
      else
        expect(failures.first.values_at(0, 2, 5)).to eq(["Ctl", "::Helper", 2])
      end
    end

    # The reviewer's g_sup: the variable is duplicated in `Base` itself and inherited, which is no mixin.
    it "carries no mixin count for a variable duplicated in an inherited class (g_sup)" do
      File.write(File.join(tmpdir, "other.rbs"), "class Base\n  @x: String\nend\n")
      loader = build_loader("class Base\n  @x: String\nend\nclass Sub < Base\nend\n", "")
      expect(build_both(loader, "Sub").first.values_at(0, 2, 5)).to eq(["Sub", "::Base", nil])
    end

    # A module that declares the variable twice is its own duplicate, however often a class mixes it in.
    it "carries no mixin count when the owner itself declares the variable twice" do
      File.write(File.join(tmpdir, "other.rbs"), "module Helper\n  @user: String\nend\n")
      loader = build_loader("module Helper\n  @user: String\nend\nclass Ctl\n  include Helper\n  include Helper\nend\n",
                            "")
      expect(build_both(loader, "Ctl").first.values_at(0, 2, 5)).to eq(["Ctl", "::Helper", nil])
    end

    # The stderr banner names an inline-RBS buffer by the `.rb` file it came from.
    it "labels inline buffers by their .rb file in the stderr warning" do
      loader = described_class.new(virtual_rbs: [["virtual:rbs-inline:/app/lib/b.rb", "class Foo\n  @x: String\nend\n"],
                                                 ["virtual:rbs-inline:/app/lib/c.rb",
                                                  "class Foo\n  @x: String\nend\n"]])
      messages = []
      allow(loader).to receive(:warn) { |msg| messages << msg }
      loader.instance_definition("Foo")
      expect(messages.join).to include("- /app/lib/b.rb (inline RBS via rbs-inline)",
                                       "- /app/lib/c.rb (inline RBS via rbs-inline)")
    end

    it "names the declarations that mix the module in when the duplicate comes through a mixin" do
      File.write(File.join(tmpdir, "other.rbs"), "class Ctl\n  include Helper\nend\n")
      loader = build_loader("module Helper\n  @user: String\nend\nclass Ctl\n  include Helper\nend\n", "")
      failures = build_both(loader, "Ctl")
      if rbs_counts_one_declaration_once?
        expect(failures).to be_empty
        expect(loader.instance_definition("Ctl").instance_variables[:@user].type.to_s).to eq("::String")
      else
        expect(failures.first[0..2]).to eq(["Ctl", "RBS::InstanceVariableDuplicationError", "::Helper"])
        expect(failures.first[3]).to contain_exactly(sig_file, File.join(tmpdir, "other.rbs"))
      end
    end

    it "names both declarations of a superclass mismatch" do
      File.write(File.join(tmpdir, "other.rbs"), "class Greeter < ::Exception\nend\n")
      loader = build_loader("class Greeter < ::StandardError\nend\n", "")
      failure = build_both(loader).first
      expect(failure[1]).to eq("RBS::SuperclassMismatchError")
      expect(failure[3]).to contain_exactly(sig_file, File.join(tmpdir, "other.rbs"))
    end
  end

  # A declaration name with a leading `::` is absolute: it resets the enclosing prefix, so the class it
  # keys under is the one RBS defines, not the one its text sits in (issue #2474).
  describe "declaration names resolve as RBS resolves them before keying (issue #2474)" do
    # The `[class key, nesting]` pair {RbsLoader.each_declared_member} yields for each method of one source.
    # A nested declaration is yielded too, as a member of its parent, so only method definitions are kept.
    def keyed_declarations(source)
      decls = described_class.send(:parse_signature_source, "table.rbs", source)
      pairs = []
      described_class.each_declared_member(decls) do |class_name, member, _visibility, nesting|
        pairs << [class_name, nesting] if member.is_a?(RBS::AST::Members::MethodDefinition)
      end
      pairs
    end

    it "keys a class relative to the enclosing module (guard)" do
      expect(keyed_declarations("module A\n  class Abs\n    def m: () -> untyped\n  end\nend\n"))
        .to eq([["A::Abs", "A/Abs"]])
    end

    # The nesting keeps the written `::Abs`, so a mixin inside it still keys by the spelling it has.
    it "keys an absolute class as the top-level name, not under the enclosing module" do
      expect(keyed_declarations("module A\n  class ::Abs\n    def m: () -> untyped\n  end\nend\n"))
        .to eq([["Abs", "A/::Abs"]])
    end

    it "keys an absolute qualified class as its own qualified name" do
      expect(keyed_declarations("module A\n  class ::B::C\n    def m: () -> untyped\n  end\nend\n"))
        .to eq([["B::C", "A/::B::C"]])
    end

    it "keys a relative qualified class under the enclosing module (guard)" do
      expect(keyed_declarations("module A\n  class B::C\n    def m: () -> untyped\n  end\nend\n"))
        .to eq([["A::B::C", "A/B::C"]])
    end

    it "nests the children of an absolute declaration under the reset prefix" do
      source = "module A\n  module ::X\n    class Y\n      def m: () -> untyped\n    end\n  end\nend\n"
      expect(keyed_declarations(source))
        .to eq([["X::Y", "A/::X/Y"]])
    end

    # The same reset applies to the class names the generic-arity check looks up (`each_declared_class`).
    it "yields the absolute name of every class declaration, resetting at a leading ::" do
      decls = described_class.send(:parse_signature_source, "table.rbs",
                                   "module A\n  class Abs\n  end\n  class ::Abs2\n  end\n  class B::C\n  end\n  " \
                                   "module ::X\n    class Y\n    end\n  end\nend\n")
      names = []
      described_class.send(:each_declared_class, decls) { |name, _arity| names << name }
      expect(names).to eq(["::A::Abs", "::Abs2", "::A::B::C", "::X::Y"])
    end

    # The issue's shape end to end: `sig/` declares the top-level `::Abs` inside `module A`, next to an
    # inline `A::Abs`. They are different classes, so no member collides and neither side is stood down.
    describe "a sig/ absolute declaration beside an inline class of the enclosing name" do
      let(:tmpdir) { Dir.mktmpdir("rigor-rbs-loader-absolute-name-spec-") }
      let(:sig_file) { File.join(tmpdir, "abs.rbs") }
      let(:virtual_name) { "virtual:rbs-inline:/app/lib/abs.rb" }

      after { FileUtils.rm_rf(tmpdir) }

      def build_loader(sig, inline)
        File.write(sig_file, sig)
        loader = described_class.new(signature_paths: [tmpdir], virtual_rbs: [[virtual_name, inline]])
        allow(loader).to receive(:warn)
        loader
      end

      def rows(loader)
        loader.member_consistency(proof: Rigor::Environment::MemberConsistency::RbsProof.new(loader))
              .map { |r| [r.class_name, r.method_name, r.outcome] }
      end

      it "reports no collision for the false match and keeps both classes' members" do
        loader = build_loader("module A\n  class ::Abs\n    def shared: () -> ::Integer\n  end\nend\n",
                              "module A\n  class Abs\n    def shared: () -> ::String\n  end\nend\n")
        expect(rows(loader)).to be_empty
        expect(loader.instance_definition("Abs").methods[:shared].method_types.map(&:to_s))
          .to eq(["() -> ::Integer"])
        expect(loader.instance_definition("A::Abs").methods[:shared].method_types.map(&:to_s))
          .to eq(["() -> ::String"])
      end

      # The real collision stays: two declarations of the one absolute name `::Abs`, one in `sig/` under
      # `module A` and one inline at the top level, do report.
      it "still reports a real collision between two declarations of the same absolute name" do
        loader = build_loader("module A\n  class ::Abs\n    def shared: () -> ::Integer\n  end\nend\n",
                              "class Abs\n  def shared: () -> ::String\nend\n")
        expect(rows(loader)).to eq([["Abs", :shared, :contradiction]])
      end

      # When the inline side binds, the `sig/` member under `module A; class ::Abs` is stood down by its
      # absolute key, so the definition builds with the inline member alone instead of two `shared` methods.
      it "stands down the sig/ member of an absolute declaration when the inline side binds" do
        loader = build_loader("module A\n  class ::Abs\n    def name: () -> untyped\n  end\nend\n",
                              "class Abs\n  %a{rigor:v1:return: non-empty-string}\n  def name: () -> ::String\nend\n")
        expect(rows(loader).map(&:last)).to eq([:inline])
        expect(loader.definition_build_failures).to be_empty
        expect(loader.instance_definition("Abs").methods[:name].method_types.map(&:to_s)).to eq(["() -> ::String"])
      end
    end
  end

  # Issue #1713 — a gated vendored directory loads less what another source declares.
  describe "partial stand-down of a required-feature-gated vendored directory" do
    let(:tmpdir) { Dir.mktmpdir("rigor-rbs-loader-gated-spec-") }
    let(:libraries) do
      Rigor::Environment::DEFAULT_LIBRARIES + [Rigor::Environment::RequiredFeatures.token("prime")]
    end

    after { FileUtils.rm_rf(tmpdir) }

    def build_loader(cache_root = nil)
      store = cache_root && Rigor::Cache::Store.new(root: cache_root)
      described_class.new(libraries: libraries, signature_paths: [tmpdir], cache_store: store)
    end

    it "derives the same stand-down from an environment served by the env cache" do
      File.write(File.join(tmpdir, "ext.rbs"), "class Integer\n  def prime?: () -> bool\nend\n")
      root = File.join(tmpdir, ".rigor", "cache")
      cold = build_loader(root).vendored_standdowns
      warm = build_loader(root).vendored_standdowns

      expect(cold).to eq([["prime", [["Integer#prime?", File.join(tmpdir, "ext.rbs"), "member"]], false]])
      expect(warm).to eq(cold)
    end

    # A shell carries no superclass, so loaded ahead of a project declaration that carries none either it would
    # become the class's primary declaration and take the class out of the project's own.
    it "keeps a shelled class the project's own" do
      File.write(File.join(tmpdir, "prime.rbs"), "class Prime[T]\n  def extra: () -> T\nend\n")
      loader = build_loader

      expect(loader.vendored_standdowns).to eq([["prime", [["Prime", File.join(tmpdir, "prime.rbs"), "type"]], false]])
      expect(loader.project_declared_classes).to include("Prime")
      expect(loader.instance_method(class_name: "Integer", method_name: :prime_division)).not_to be_nil
    end

    # Shapes the shipped prime signatures do not carry, through a stand-in gated directory.
    describe "with a stand-in gated directory" do
      # Outside `tmpdir`, which is the signature path.
      let(:vendored_root) { Dir.mktmpdir("rigor-rbs-loader-vendored-") }
      let(:vendored) { File.join(vendored_root, "prime") }

      after { FileUtils.rm_rf(vendored_root) }

      before do
        FileUtils.mkdir_p(vendored)
        root = Pathname(vendored)
        allow(described_class).to receive_messages(vendored_gem_sig_paths: [root], gated_dir_root: root)
      end

      def standdown_entries(loader)
        loader.vendored_standdowns.flat_map { |_dir, entries, _whole| entries }
      end

      it "narrows a def self? to the side another source does not declare" do
        File.write(File.join(vendored, "both.rbs"), "class Integer\n  def self?.zzz_both: () -> Integer\nend\n")
        File.write(File.join(tmpdir, "ext.rbs"), "class Integer\n  def self.zzz_both: () -> String\nend\n")
        loader = build_loader

        expect(loader.instance_method(class_name: "Integer", method_name: :zzz_both)&.accessibility).to eq(:private)
        expect(loader.singleton_method(class_name: "Integer", method_name: :zzz_both).method_types.map(&:to_s))
          .to eq(["() -> ::String"])
        expect(standdown_entries(loader)).to eq([["Integer.zzz_both", File.join(tmpdir, "ext.rbs"), "member"]])
      end

      # The subclass fails only because the project made its superclass a module; no other source declares the
      # subclass, so it keeps its own members and reads as a synthesized stub type for what it inherited.
      it "keeps a failing type no other source declares, without its superclass, as a stub type" do
        File.write(File.join(vendored, "tree.rbs"), <<~RBS)
          class ZzzBase
            def from_base: () -> Integer
          end
          class ZzzChild < ZzzBase
            def own: () -> Integer
          end
        RBS
        File.write(File.join(tmpdir, "base.rbs"), "module ZzzBase\nend\n")
        loader = build_loader

        expect(loader.instance_method(class_name: "ZzzChild", method_name: :own)).not_to be_nil
        expect(loader.synthesized_type_names).to include("ZzzChild")
        expect(standdown_entries(loader)).to contain_exactly(
          ["ZzzBase", File.join(tmpdir, "base.rbs"), "type"], ["ZzzChild", nil, "open"]
        )
      end

      # Only the trial build sees the superclass disagree with core's `Integer < Numeric`; the type is shelled,
      # and core's declaration is not named as if it were the project's clashing one.
      it "names no cause for a type that only failed beside core" do
        File.write(File.join(vendored, "int.rbs"), "class Integer < String\n  def zzz_own: () -> Integer\nend\n")
        loader = build_loader

        expect(standdown_entries(loader)).to eq([["Integer", nil, "type"]])
        expect(loader.instance_method(class_name: "Integer", method_name: :succ)).not_to be_nil
      end
    end

    it "reports nothing, and builds nothing, when no gated directory is active" do
      loader = described_class.new(signature_paths: [tmpdir])

      expect(loader.vendored_standdowns).to eq([])
      expect(loader.instance_variable_get(:@state)[:env_loaded]).to be_nil
    end
  end

  # #3828 — a `use Nope::*` in a project `sig/` file whose namespace no declaration lives under. RBS raised `KeyError`
  # resolving it and took the whole environment down. The file is quarantined whole, as an unparseable one is (ADR-5):
  # dropping only the clause was refused, since it rebinds the file's bare names to same-named top-level types.
  describe "unresolvable `use` clause in a project sig file (issue #3828)" do
    let(:tmpdir) { Dir.mktmpdir("rigor-rbs-use-clause-spec-") }

    after { FileUtils.rm_rf(tmpdir) }

    before do
      skip "requires the sources-based RBS::Environment (rbs 4.x)" unless RBS::Environment.new.respond_to?(:sources)
    end

    def write_book(body)
      File.write(File.join(tmpdir, "book.rbs"), body)
      File.write(File.join(tmpdir, "greeter.rbs"), "class Greeter\n  def greet: () -> String\nend\n")
    end

    def build_loader(cache_store: nil)
      described_class.new(libraries: Rigor::Environment::DEFAULT_LIBRARIES, signature_paths: [tmpdir],
                          cache_store: cache_store)
    end

    it "quarantines the file whole, keeps the other files, and names the clause" do
      # The reviewer's fixture: `Queue` is `Nope::Queue` (Ruby-only), which must not bind to `::Queue`.
      write_book("use Nope::*\n\nclass Book\n  def q: () -> Queue\nend\n")
      loader = build_loader

      expect(loader.send(:env)).not_to be_nil
      expect(loader.env_build_failure).to be_nil
      expect(loader.class_known?("Book")).to be(false)
      expect(loader.class_known?("Greeter")).to be(true)
      quarantined = loader.quarantined_signatures.to_h
      expect(quarantined.keys).to eq([File.join(tmpdir, "book.rbs")])
      expect(quarantined.values.first).to include("use Nope::* names a namespace no declaration lives under")
    end

    it "keeps the quarantine on a warm cache HIT, where the build never ran" do
      write_book("use Nope::*\n\nclass Book\n  def q: () -> Queue\nend\n")
      cache_store = Rigor::Cache::Store.new(root: File.join(tmpdir, ".rigor", "cache"))
      build_loader(cache_store: cache_store).send(:env)

      warm = build_loader(cache_store: cache_store)
      expect(warm.send(:env)).not_to be_nil
      expect(warm.class_known?("Book")).to be(false)
      expect(warm.quarantined_signatures.to_h.values.first).to include("use Nope::*")
    end

    it "quarantines a file whose undeclared namespace is referenced by an explicit name in another file" do
      write_book("use Ref::*\n\nclass Book\n  def f: () -> Ref::Foo\nend\n")
      loader = build_loader

      expect(loader.send(:env)).not_to be_nil
      expect(loader.quarantined_signatures.map(&:first)).to include(File.join(tmpdir, "book.rbs"))
      expect(loader.class_known?("Book")).to be(false)
    end

    it "keeps a wildcard whose namespace a declaration defines, and it still resolves" do
      File.write(File.join(tmpdir, "ledger.rbs"), "module Ledger\n  class Entry\n  end\nend\n")
      write_book("use Ledger::*\n\nclass Book\n  def e: () -> Entry\nend\n")
      loader = build_loader

      expect(loader.send(:env)).not_to be_nil
      expect(loader.quarantined_signatures).to be_empty
      expect(loader.class_known?("Book")).to be(true)
      return_type = loader.instance_definition("Book").methods[:e].method_types.first.type.return_type
      expect(return_type.to_s).to eq("::Ledger::Entry")
    end

    # A reader of a namespace that only a quarantined file declares is orphaned by that quarantine: RBS would raise
    # `KeyError` on it, so the quarantine cascades until nothing is orphaned.
    it "quarantines a second-order reader whose namespace only a quarantined file declared" do
      File.write(File.join(tmpdir, "a.rbs"),
                 "use Nope::*\nmodule Alpha\n  class K\n    def k: () -> Integer\n  end\nend\n")
      File.write(File.join(tmpdir, "b.rbs"), "use Alpha::*\nclass B\n  def k: () -> K\nend\n")
      allow(Rigor::Environment::UnresolvableUseClauses).to receive(:recover).and_call_original
      loader = build_loader

      expect(loader.send(:env)).not_to be_nil
      # The prepare fixpoint caught the cascade, not the backstop.
      expect(Rigor::Environment::UnresolvableUseClauses).not_to have_received(:recover)
      expect(loader.class_known?("B")).to be(false)
      expect(loader.class_known?("String")).to be(true)
      expect(loader.quarantined_signatures.map(&:first)).to contain_exactly(
        File.join(tmpdir, "a.rbs"), File.join(tmpdir, "b.rbs")
      )
    end

    it "quarantines a third-order reader in a chain of orphaned namespaces" do
      File.write(File.join(tmpdir, "a.rbs"),
                 "use Nope::*\nmodule Alpha\n  class K\n    def k: () -> Integer\n  end\nend\n")
      File.write(File.join(tmpdir, "b.rbs"), "use Alpha::*\nmodule Beta\n  class M\n    def m: () -> K\n  end\nend\n")
      File.write(File.join(tmpdir, "c.rbs"), "use Beta::*\nclass C\n  def c: () -> M\nend\n")
      allow(Rigor::Environment::UnresolvableUseClauses).to receive(:recover).and_call_original
      loader = build_loader

      expect(loader.send(:env)).not_to be_nil
      expect(Rigor::Environment::UnresolvableUseClauses).not_to have_received(:recover)
      expect(loader.class_known?("C")).to be(false)
      expect(loader.quarantined_signatures.map(&:first)).to contain_exactly(
        File.join(tmpdir, "a.rbs"), File.join(tmpdir, "b.rbs"), File.join(tmpdir, "c.rbs")
      )
    end

    it "quarantines an inline reader of a namespace only a quarantined project file declared" do
      File.write(File.join(tmpdir, "a.rbs"),
                 "use Nope::*\nmodule Alpha\n  class K\n    def k: () -> Integer\n  end\nend\n")
      inline = ["virtual:rbs-inline:v.rb", "use Alpha::*\nclass V\n  def k: () -> K\nend\n"]
      loader = described_class.new(libraries: Rigor::Environment::DEFAULT_LIBRARIES, signature_paths: [tmpdir],
                                   virtual_rbs: [inline])

      expect(loader.send(:env)).not_to be_nil
      expect(loader.class_known?("String")).to be(true)
      # The precise path drops the inline clause, so V stays known. A backstop recovery would unload V instead.
      expect(loader.class_known?("V")).to be(true)
      expect(loader.quarantined_signatures.map(&:first)).to include(File.join(tmpdir, "a.rbs"))
    end

    # A buffer named by a Pathname is never matched by name, so an unload by name removes nothing and a fixpoint that
    # collects names spins forever. The loop unloads by buffer and stops when a pass removes nothing.
    it "terminates on a Pathname-named project buffer and quarantines it" do
      path = File.join(tmpdir, "lib.rbs")
      File.write(path, "use LibNope::*\nclass LibThing\nend\n")
      buffer = RBS::Buffer.new(name: Pathname(path), content: File.read(path))
      _buffer, directives, decls = RBS::Parser.parse_signature(buffer)
      env = RBS::Environment.new
      env.add_source(RBS::Source::RBS.new(buffer, directives, decls))

      result = Timeout.timeout(10) do
        Rigor::Environment::UnresolvableUseClauses.prepare(env, Set.new, Set[path])
      end

      expect(result.sources.map { |source| source.buffer.name.to_s }).not_to include(path)
    end

    # The backstop: a `KeyError` from RBS's use map that the prepare pass did not catch must not end the run.
    it "recovers a use-map KeyError the prepare pass missed, quarantining the wildcard sources" do
      File.write(File.join(tmpdir, "a.rbs"), "use Nope::*\nclass A\nend\n")
      allow(Rigor::Environment::UnresolvableUseClauses).to receive(:prepare) { |env, *| env }
      loader = build_loader

      expect(loader.send(:env)).not_to be_nil
      expect(loader.class_known?("String")).to be(true)
      if Gem::Version.new(RBS::VERSION) >= Gem::Version.new("4.3")
        # RBS 4.3's builder tolerates an unresolvable use clause instead of raising the `KeyError` the backstop
        # catches, so nothing is quarantined and the run proceeds.
        expect(loader.quarantined_signatures.map(&:first)).not_to include(File.join(tmpdir, "a.rbs"))
      else
        expect(loader.quarantined_signatures.map(&:first)).to include(File.join(tmpdir, "a.rbs"))
      end
    end

    # The backstop is narrow: a `KeyError` raised outside RBS's use map propagates instead of being swallowed.
    it "does not swallow a KeyError that is not raised by RBS's use map" do
      write_book("class Book\nend\n")
      allow(Rigor::Environment::UnresolvableUseClauses).to receive(:prepare) do |env, *|
        allow(env).to receive(:resolve_type_names).and_raise(KeyError, "unrelated")
        env
      end

      expect { build_loader.send(:env) }.to raise_error(KeyError, "unrelated")
    end
  end

  # Issue #4102 — rbs 4.3 (ruby/rbs#3200) parses an empty member list as a shared frozen Array. The stand-down pass
  # must leave such a declaration alone rather than `reject!` on it, which raised and took the whole environment
  # build down to the plugin-less fallback. Frozen by hand, so the example pins the same shape on every rbs line.
  describe ".strip_members!" do
    it "skips a declaration whose member list is a frozen empty Array, and still strips its nested members" do
      require "rigor/environment/member_consistency/imports"
      _buffer, _directives, decls = RBS::Parser.parse_signature(<<~RBS)
        class Empty
        end
        module NS
          class Empty
          end
          class E
            def f: () -> Integer
            def g: () -> Integer
          end
        end
      RBS
      [decls.first, decls.last.members.first].each { |decl| decl.members.freeze }

      described_class.send(:strip_members!, decls, Set[["NS::E", :f, :instance]])

      expect(decls.last.members.last.members.map(&:name)).to eq([:g])
    end
  end
end
