# frozen_string_literal: true

# Issue #4189 — an overlay that is an `| ...` continuation of a core method loads only where the core being loaded
# declares that method (`CoreContinuationOverlays`).
#
# `core_root:` replaces the `rbs` gem's core, so `RBS::VERSION` cannot say what the core holds. With no base method
# the class raises `InvalidOverloadMethodError` and reads `Dynamic[top]`, losing every diagnostic on it.
#
# Each example runs on a copy of the running `rbs` gem's core (about 2 MB), edited to lack or to declare the methods,
# so both answers are asked on every rbs line.
require "spec_helper"

module CoreContinuationOverlaySpec
  # `[class, method, core file, overlay file, a declaration of the method as a core would spell it]`. An overlay that
  # continues several methods has a row for each.
  CONTINUATIONS = [
    ["RubyVM::InstructionSequence", :to_binary, "ruby_vm.rbs", "ruby_vm_to_binary.rbs",
     "class RubyVM\n  class InstructionSequence\n    def to_binary: () -> String\n  end\nend\n"],
    ["RubyVM::YJIT", :runtime_stats, "ruby_vm.rbs", "ruby_vm_runtime_stats.rbs",
     "module RubyVM::YJIT\n  def self.runtime_stats: (?context: bool) -> nil\nend\n"],
    ["Proc", :refined, "proc.rbs", "proc_rbs44.rbs",
     "class Proc\n  def refined: (*Module modules) -> Proc\nend\n"],
    ["IO::Buffer", :bit_count, "io/buffer.rbs", "io_buffer_rbs44.rbs",
     "class IO\n  class Buffer\n    def bit_count: (?Integer offset, ?Integer length) -> Integer\n  end\nend\n"],
    ["IO::Buffer", :get_string, "io/buffer.rbs", "io_buffer_offsets.rbs",
     "class IO\n  class Buffer\n    def get_string: (?Integer offset) -> String\n  end\nend\n"],
    ["IO::Buffer", :clear, "io/buffer.rbs", "io_buffer_offsets.rbs",
     "class IO\n  class Buffer\n    def clear: (?Integer value) -> self\n  end\nend\n"],
    ["IO::Buffer", :hexdump, "io/buffer.rbs", "io_buffer_offsets.rbs",
     "class IO\n  class Buffer\n    def hexdump: () -> String\n  end\nend\n"],
    ["Range", :%, "range.rbs", "range_percent.rbs",
     "class Range[out Elem]\n  def %: (Numeric n) -> Enumerator[Elem, self]\nend\n"],
    ["IO", :pid, "io.rbs", "io_pid.rbs", "class IO\n  def pid: () -> Integer?\nend\n"],
    ["IO", :popen, "io.rbs", "io_popen_options.rbs",
     "class IO\n  def self.popen: (string cmd, string mode) -> IO\nend\n"],
    ["SystemCallError", :errno, "errors.rbs", "system_call_error_errno.rbs",
     "class SystemCallError\n  def errno: () -> Integer?\nend\n"],
    ["Thread", :native_thread_id, "thread.rbs", "thread_native_thread_id.rbs",
     "class Thread\n  def native_thread_id: () -> Integer?\nend\n"]
  ].then do |rows|
    if Gem::Version.new(RBS::VERSION) < Gem::Version.new("4.4")
      rows << ["Ractor::Port", :receive, "ractor.rbs", "ractor_port_timeout.rbs",
               "class Ractor\n  class Port[T = untyped]\n    def receive: () -> T\n  end\nend\n"]
    end
    if Gem::Version.new(RBS::VERSION) >= Gem::Version.new("4.3")
      rows << ["Thread", :handle_interrupt, "thread.rbs", "thread_handle_interrupt.rbs",
               "class Thread\n  def self.handle_interrupt: (untyped hash) -> untyped\nend\n"]
    end
    rows
  end.freeze
end

RSpec.describe "core overlays that continue a core method", type: :runner do
  let(:tmp) { Dir.mktmpdir("rigor-core-continuation-") }
  let(:core) { File.join(tmp, "core") }
  # The singleton methods among the continuations; the rest are instance methods.
  let(:singleton_methods) { %i[runtime_stats handle_interrupt popen] }

  before { FileUtils.cp_r(RBS::EnvironmentLoader::DEFAULT_CORE_ROOT.to_s, core) }

  after { FileUtils.remove_entry(tmp) }

  # Cuts every `def` of `method_name` on `class_name` out of one file of the copy.
  def remove_method(relative, class_name, method_name)
    path = File.join(core, relative)
    content = File.read(path, encoding: "UTF-8")
    _, _, decls = RBS::Parser.parse_signature(RBS::Buffer.new(name: path, content: content))
    ranges = method_locations(decls, nil, class_name, method_name).map do |location|
      location.start_pos...location.end_pos
    end
    ranges.sort_by(&:begin).reverse_each { |range| content[range] = "" }
    File.write(path, content)
  end

  def method_locations(decls, namespace, class_name, method_name)
    decls.flat_map do |decl|
      next [] unless decl.respond_to?(:members)

      name = decl.name.to_s
      full = namespace && !name.start_with?("::") ? "#{namespace}::#{name}" : name.delete_prefix("::")
      own = if full == class_name
              decl.members.grep(RBS::AST::Members::MethodDefinition)
                  .select { |member| member.name == method_name }
                  .map(&:location)
            else
              []
            end
      own + method_locations(decl.members, full, class_name, method_name)
    end
  end

  def loader
    Rigor::Environment::RbsLoader.new(libraries: [], core_root: core)
  end

  def definition_of(class_name, method_name)
    return loader.singleton_definition(class_name) if singleton_methods.include?(method_name)

    loader.instance_definition(class_name)
  end

  def sources(definition, method_name)
    method = definition.methods[method_name]
    method ? method.defs.map { |d| File.basename(d.member.location.buffer.name.to_s) }.uniq : []
  end

  describe "on a core that lacks the methods" do
    before do
      CoreContinuationOverlaySpec::CONTINUATIONS.each do |class_name, method_name, file, _, _|
        remove_method(file, class_name, method_name)
      end
    end

    CoreContinuationOverlaySpec::CONTINUATIONS.each do |class_name, method_name, _file, overlay, _|
      it "builds #{class_name} without the #{overlay} arm of ##{method_name}" do
        definition = definition_of(class_name, method_name)

        expect(definition).not_to be_nil, "#{class_name} did not build"
        expect(sources(definition, method_name)).not_to include(overlay)
      end
    end

    it "does not take a singleton method of the same name for the base" do
      File.write(File.join(core, "proc.rbs"), "\nclass Proc\n  def self.refined: () -> Integer\nend\n", mode: "a")

      expect(loader.instance_definition("Proc")).not_to be_nil
    end

    it "does not take an instance method of the same name for a singleton base" do
      File.write(File.join(core, "ruby_vm.rbs"),
                 "\nmodule RubyVM::YJIT\n  def runtime_stats: () -> Integer\nend\n", mode: "a")

      definition = loader.singleton_definition("RubyVM::YJIT")
      expect(definition).not_to be_nil, "RubyVM::YJIT did not build"
      expect(sources(definition, :runtime_stats)).not_to include("ruby_vm_runtime_stats.rbs")
    end

    it "still reports an undefined method on Proc, Range and IO::Buffer" do
      result = analyze(<<~RUBY, config: { "core_root" => core })
        (1..10).no_such_range
        proc { |x| x }.no_such_proc
        IO::Buffer.new(3).no_such_buf
      RUBY

      expect(result.diagnostics.select(&:error?).map { |d| [d.line, d.qualified_rule] }).to eq(
        [[1, "call.undefined-method"], [2, "call.undefined-method"], [3, "call.undefined-method"]]
      )
    end
  end

  # One missing base degrades the whole class, so a file that continues several methods stands down for any one.
  %i[get_string clear hexdump].each do |method_name|
    it "leaves io_buffer_offsets.rbs out of a core that lacks only IO::Buffer##{method_name}" do
      remove_method("io/buffer.rbs", "IO::Buffer", method_name)
      definition = loader.instance_definition("IO::Buffer")

      expect(definition).not_to be_nil, "IO::Buffer did not build"
      others = %i[get_string clear hexdump] - [method_name]
      expect(others.flat_map { |other| sources(definition, other) }).not_to include("io_buffer_offsets.rbs")
    end
  end

  describe "on a core that declares the methods" do
    before do
      CoreContinuationOverlaySpec::CONTINUATIONS.each do |class_name, method_name, file, _, declaration|
        remove_method(file, class_name, method_name)
        File.write(File.join(core, file), "\n#{declaration}", mode: "a")
      end
    end

    CoreContinuationOverlaySpec::CONTINUATIONS.each do |class_name, method_name, file, overlay, _|
      it "continues #{class_name}##{method_name} with #{overlay}, whatever rbs declares" do
        definition = definition_of(class_name, method_name)

        expect(definition).not_to be_nil, "#{class_name} did not build"
        expect(sources(definition, method_name)).to include(overlay, File.basename(file))
      end
    end

    # The env cache is keyed on the core's files, so the answer cannot outlive an edit to them.
    it "keys the env cache differently once a method leaves the same core" do
      before_edit = Rigor::Cache::RbsDescriptor.build(loader)
      remove_method("proc.rbs", "Proc", :refined)

      expect(Rigor::Cache::RbsDescriptor.build(loader)).not_to eq(before_edit)
    end
  end
end
