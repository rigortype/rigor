# frozen_string_literal: true

require "tmpdir"

# Issue #4399 — remaining Ruby 4.1 core methods, constants, and keywords in `data/core_overlay/` for `rbs < 4.4`,
# standing down on `rbs >= 4.4` where upstream declares them.
#
# Lives under `spec/rigor/environment` so CI's `rbs-compat` matrix runs it on both `rbs 3.x` and `rbs 4.x`.
RSpec.describe "Ruby 4.1 core overlay additions (#4399)", type: :runner do
  let(:upstream_line) { self.class.upstream_line? }

  def self.upstream_line?
    Gem::Version.new(RBS::VERSION) >= Gem::Version.new("4.4")
  end

  def definition(loader, class_name, kind)
    kind == :instance ? loader.instance_definition(class_name) : loader.singleton_definition(class_name)
  end

  def declaring_files(method)
    method.defs.map { |d| d.member.location.buffer.name.to_s }.uniq
  end

  def dumps(result)
    result.diagnostics.filter_map { |d| d.message.delete_prefix("dump_type: ") if d.message.start_with?("dump_type") }
  end

  describe "the bundled environment" do
    let(:loader) { Rigor::Environment::RbsLoader.new(libraries: []) }

    lazy_overlay = if Gem::Version.new(RBS::VERSION) >= Gem::Version.new("3.6")
                     "enumerator_lazy_tap_each.rbs"
                   else
                     "enumerator_lazy_tap_each_rbs35.rbs"
                   end
    [
      ["Dir", :singleton, %i[scan], "dir.rbs"],
      ["Dir", :instance, %i[scan], "dir.rbs"],
      ["Enumerator::Lazy", :instance, %i[tap_each], lazy_overlay],
      ["GC::Profiler", :singleton, %i[configure raw_data], "gc_profiler.rbs"],
      ["IO::Buffer", :instance, %i[advance source], "io_buffer.rbs"],
      ["Ractor", :instance, %i[alive? receive], "ractor_ruby41.rbs"],
      ["Ractor", :singleton, %i[receive], "ractor_ruby41.rbs"],
      ["Ractor", :singleton, %i[select], "ractor_port_timeout.rbs"],
      ["Ractor::Port", :instance, %i[receive], "ractor_port_timeout.rbs"],
      ["RubyVM::YJIT", :singleton, %i[max_compile_time_ns max_compile_time_ns= total_compile_time_ns],
       "ruby_vm_yjit.rbs"]
    ].each do |class_name, kind, methods, file|
      it "declares #{class_name} #{kind} #{methods.join(', ')} from #{upstream_line? ? 'rbs itself' : file}" do
        methods_table = definition(loader, class_name, kind)&.methods
        expect(methods_table).not_to be_nil, "#{class_name} did not build"

        methods.each do |name|
          expect(methods_table[name]).not_to be_nil, "#{class_name}##{name} is not declared"
          expected = upstream_line ? a_string_matching(%r{/rbs-[^/]+/core/}) : end_with("/data/core_overlay/#{file}")
          if !upstream_line && %i[raw_data receive select].include?(name)
            expect(declaring_files(methods_table[name])).to include(expected)
          else
            expect(declaring_files(methods_table[name])).to contain_exactly(expected)
          end
        end
      end
    end

    it "loads the #4399 overlay files only under rbs < 4.4" do
      env = Rigor::Environment::RbsLoader.build_env_for(libraries: [], signature_paths: [])
      buffers = env.class_decls.each_value.flat_map do |entry|
        Rigor::Environment::RbsLoader.entry_declarations(entry).map { |decl| decl.location.buffer.name.to_s }
      end
      loaded = buffers.grep(%r{/data/core_overlay/}).to_set { |name| File.basename(name) }
      lazy_file = if Gem::Version.new(RBS::VERSION) >= Gem::Version.new("3.6")
                    "enumerator_lazy_tap_each.rbs"
                  else
                    "enumerator_lazy_tap_each_rbs35.rbs"
                  end
      gated = ["dir.rbs", lazy_file, "gc_profiler.rbs", "io_buffer.rbs", "ractor_port_timeout.rbs",
               "ractor_ruby41.rbs", "ruby_vm_yjit.rbs"]
      overlay_files = gated + %w[enumerator_lazy_tap_each.rbs enumerator_lazy_tap_each_rbs35.rbs]

      expect(loaded & overlay_files.to_set).to eq(upstream_line ? Set[] : gated.to_set)
    end

    it "does not depend on Time::_Timeout in ractor overlays" do
      %w[ractor_ruby41.rbs ractor_port_timeout.rbs].each do |name|
        body = File.readlines(File.expand_path("../../../data/core_overlay/#{name}", __dir__))
                   .reject { |line| line.lstrip.start_with?("#") }
                   .join
        expect(body).not_to include("Time::_Timeout")
      end
    end

    it "builds Enumerator::Lazy#tap_each when core lacks a default Return parameter",
       unless: upstream_line? do
      Dir.mktmpdir("rigor-rbs35-core-") do |tmp|
        core = File.join(tmp, "core")
        FileUtils.cp_r(RBS::EnvironmentLoader::DEFAULT_CORE_ROOT.to_s, core)
        enum_path = File.join(core, "enumerator.rbs")
        patched = File.read(enum_path).sub(/^(class Enumerator::Lazy\[out \w+, out \w+)\s*=\s*void\]/, '\1]')
        File.write(enum_path, patched)

        # On rbs < 4.3 the pre-existing `data/core_overlay/enumerator.rbs` overlay also declares
        # `Enumerator::Lazy[out E, out R = void]`, so check the overlay selection directly there and
        # build the full loader on rbs 4.3 where only the #4399 twin applies.
        overlay_dir = Pathname(File.expand_path("../../../data/core_overlay", __dir__))
        expect(
          Rigor::Environment::CoreContinuationOverlays.loads?(overlay_dir.join("enumerator_lazy_tap_each.rbs"),
                                                              Pathname(core))
        ).to be(false)
        expect(
          Rigor::Environment::CoreContinuationOverlays.loads?(overlay_dir.join("enumerator_lazy_tap_each_rbs35.rbs"),
                                                              Pathname(core))
        ).to be(true)

        next if Gem::Version.new(RBS::VERSION) < Gem::Version.new("4.3")

        rbs35_loader = Rigor::Environment::RbsLoader.new(libraries: [], core_root: core)
        lazy_methods = rbs35_loader.instance_definition("Enumerator::Lazy")&.methods
        expect(lazy_methods).to include(:tap_each, :force)
        expect(declaring_files(lazy_methods[:tap_each])).to contain_exactly(
          end_with("/data/core_overlay/enumerator_lazy_tap_each_rbs35.rbs")
        )
      end
    end

    it "preserves private visibility on Ractor#receive" do
      expect(loader.instance_definition("Ractor").methods[:receive].private?).to be(true)
    end

    it "declares IO::Buffer::MAP_ALIGNMENT as Integer and leaves RubyVM::ZJIT undeclared" do
      expect(loader.constant_type("IO::Buffer::MAP_ALIGNMENT")).to eq(Rigor::Type::Nominal.new("Integer"))
      expect(loader.class_known?("RubyVM::ZJIT")).to be(false)
    end
  end

  describe "valid calls and inferred return types" do
    it "accepts Dir.scan and Dir#scan and infers their array and block yields" do
      entry_union = ":blockSpecial | :characterSpecial | :directory | :fifo | :file | :link | :socket | :unknown"
      result = analyze(<<~RUBY)
        require "rigor/testing"
        include Rigor::Testing

        dump_type(Dir.scan("a"))
        dir_block = Dir.scan("a", encoding: "UTF-8") { |name, kind| dump_type(name); dump_type(kind) }
        dump_type(dir_block)
        d = Dir.new("a")
        dump_type(d.scan)
        inst_block = d.scan { |name, kind| dump_type(name); dump_type(kind) }
        dump_type(inst_block)
      RUBY

      expect(result.diagnostics.select(&:error?)).to be_empty
      expect(dumps(result)).to eq(
        [
          "Array[[String, #{entry_union}]]",
          "String", entry_union, "nil",
          "Array[[String, #{entry_union}]]",
          "String", entry_union, "nil"
        ]
      )
    end

    it "accepts Enumerator::Lazy#tap_each and chains lazily" do
      result = analyze(<<~RUBY)
        require "rigor/testing"
        include Rigor::Testing

        chained = [1, 2, 3].lazy.tap_each { |x| dump_type(x) }.map { |x| x + 1 }
        dump_type(chained)
        dump_type(chained.force)
      RUBY

      expect(result.diagnostics.select(&:error?)).to be_empty
      expect(dumps(result)).to eq(["1 | 2 | 3", "Enumerator::Lazy[2 | 3 | 4]", "Array[2 | 3 | 4]"])
    end

    it "accepts GC::Profiler.configure and GC::Profiler.raw_data with limit: and since:" do
      result = analyze(<<~RUBY)
        require "rigor/testing"
        include Rigor::Testing

        dump_type(GC::Profiler.configure)
        dump_type(GC::Profiler.configure(max_records: 100))
        dump_type(GC::Profiler.raw_data(limit: 10, since: 0))
      RUBY

      expect(result.diagnostics.select(&:error?)).to be_empty
      expect(dumps(result)).to eq(["nil", "nil", "Array[Hash[Symbol, Dynamic[top]]]?"])
    end

    it "accepts IO::Buffer#advance, #source, and MAP_ALIGNMENT" do
      result = analyze(<<~RUBY)
        require "rigor/testing"
        include Rigor::Testing

        buf = IO::Buffer.new(16)
        dump_type(buf.advance(4))
        dump_type(buf.source)
        dump_type(IO::Buffer::MAP_ALIGNMENT)
      RUBY

      expect(result.diagnostics.select(&:error?)).to be_empty
      expect(dumps(result)).to eq(["IO::Buffer", "IO::Buffer | String | nil", "Integer"])
    end

    it "accepts Ractor#alive?, Ractor.receive(timeout:), Ractor.select(timeout:), and Ractor::Port#receive(timeout:)" do
      sig = { "holder.rbs" => "class Holder\n  def run: (Ractor::Port[Integer] port) -> void\nend\n" }
      result = analyze(<<~RUBY, sig: sig)
        require "rigor/testing"
        include Rigor::Testing
        class Holder
          def run(port)
            dump_type(Ractor.new { 1 }.alive?)
            dump_type(port.receive)
            dump_type(port.receive(timeout: 0.1))
            dump_type(Ractor.receive(timeout: 0.1))
            dump_type(Ractor.select(port))
            dump_type(Ractor.select(port, timeout: 0.1))
          end
        end
      RUBY

      expect(result.diagnostics.select(&:error?)).to be_empty
      expect(dumps(result)).to eq(
        ["bool", "Integer", "Integer?", "Dynamic[top]",
         "[Ractor | Ractor::Port[Dynamic[top]], Dynamic[top]]",
         "[Ractor | Ractor::Port[Dynamic[top]], Dynamic[top]]?"]
      )
    end

    it "accepts RubyVM::YJIT compile-time limit methods and leaves RubyVM::ZJIT Dynamic" do
      result = analyze(<<~RUBY)
        require "rigor/testing"
        include Rigor::Testing

        dump_type(RubyVM::YJIT.max_compile_time_ns)
        dump_type(RubyVM::YJIT.max_compile_time_ns = 1000)
        dump_type(RubyVM::YJIT.total_compile_time_ns)
        dump_type(RubyVM::ZJIT.enabled?)
      RUBY

      expect(result.diagnostics.select(&:error?)).to be_empty
      expect(dumps(result)).to eq(["Integer", "1000", "Integer", "Dynamic[top]"])
    end
  end

  describe "controls" do
    let(:control_sig) { { "holder.rbs" => "class Holder\n  def run: (Ractor::Port[Integer] port) -> void\nend\n" } }
    let(:control_source) do
      <<~RUBY
        class Holder
          def run(port)
            Dir.scanz("a")
            Dir.scan(123)
            Dir.new("a").scanz
            [1, 2, 3].lazy.tap_eachz { |x| x }
            GC::Profiler.configurez
            GC::Profiler.raw_data(1)
            IO::Buffer.new(16).advancez(4)
            IO::Buffer.new(16).advance("x")
            Ractor.new { 1 }.alivez?
            port.receivez
            RubyVM::YJIT.max_compile_time_nsz
            RubyVM::YJIT.max_compile_time_ns(1)
          end
        end
      RUBY
    end

    it "still reports misspelt methods and wrong arguments on the same receivers" do
      errors = analyze(control_source, sig: control_sig).diagnostics.select(&:error?).map do |d|
        [d.line, d.qualified_rule]
      end
      expect(errors).to eq(
        [
          [3, "call.undefined-method"], [4, "call.argument-type-mismatch"], [5, "call.undefined-method"],
          [6, "call.undefined-method"], [7, "call.undefined-method"], [8, "call.wrong-arity"],
          [9, "call.undefined-method"], [10, "call.argument-type-mismatch"], [11, "call.undefined-method"],
          [12, "call.undefined-method"], [13, "call.undefined-method"], [14, "call.wrong-arity"]
        ]
      )
    end
  end

  describe "a direct declaration of the same methods", unless: upstream_line? do
    let(:sig_dir) { Dir.mktmpdir("rigor-ruby41-additions-") }

    after { FileUtils.remove_entry(sig_dir) }

    def loader_with(signature)
      File.write(File.join(sig_dir, "direct.rbs"), signature)
      Rigor::Environment::RbsLoader.new(libraries: [], signature_paths: [sig_dir])
    end

    lazy_header = if Gem::Version.new(RBS::VERSION) >= Gem::Version.new("3.6")
                    "class Enumerator::Lazy[out E, out R = void]"
                  else
                    "class Enumerator::Lazy[out E, out R]"
                  end
    [
      ["Dir", :singleton, :scan, "class Dir\n  def self.scan: (String d) -> Array[untyped]\nend\n"],
      ["Dir", :instance, :scan, "class Dir\n  def scan: () -> Array[untyped]\nend\n"],
      ["Enumerator::Lazy", :instance, :tap_each,
       "#{lazy_header}\n  def tap_each: () { (E) -> void } -> Enumerator::Lazy[E]\nend\n"],
      ["GC::Profiler", :singleton, :configure,
       "module GC\n  module Profiler\n    def self.configure: () -> nil\n  end\nend\n"],
      ["IO::Buffer", :instance, :advance, "class IO::Buffer\n  def advance: (Integer n) -> self\nend\n"],
      ["IO::Buffer", :instance, :source, "class IO::Buffer\n  def source: () -> String?\nend\n"],
      ["Ractor", :instance, :alive?, "class Ractor\n  def alive?: () -> bool\nend\n"],
      ["RubyVM::YJIT", :singleton, :max_compile_time_ns,
       "module RubyVM::YJIT\n  def self.max_compile_time_ns: () -> Integer\nend\n"]
    ].each do |class_name, kind, name, signature|
      it "builds #{class_name} and answers #{kind} #{name} from the direct declaration" do
        methods_table = definition(loader_with(signature), class_name, kind)&.methods
        expect(methods_table).not_to be_nil, "#{class_name} did not build"
        expect(declaring_files(methods_table[name])).to contain_exactly(end_with("direct.rbs"))
      end
    end
  end
end
