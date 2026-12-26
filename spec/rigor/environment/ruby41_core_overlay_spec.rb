# frozen_string_literal: true

require "tmpdir"

# Issues #1691 and #1718 — the core overlay's Ruby 4.1 entries build on every rbs line, and stand down for a later
# declaration.
#
# No rbs release through 4.3 declares Ruby 4.1's new core methods, so `data/core_overlay/` does. rbs 4.4.0 declares
# most of them, and there those files stand down (issue #4177, `CoreOverlayTables::RBS_LINE_CORE_OVERLAYS`). Two ways
# that could go wrong silently, since Rigor fails soft to `Dynamic[top]` for a class whose definition does not build:
#
# * an overlay that does not build on one rbs line (an alias that line lacks, a `RecursiveAncestorError` from a
#   module `Kernel` includes) takes the whole class down, with every real method and typo in it;
# * a later rbs release, or a project `sig/` written for Steep, that declares the same method directly would be a
#   `DuplicatedMethodDefinitionError` against a direct overlay `def`. The overlay therefore declares each method on a
#   module the class includes, which a direct `def` overrides.
#
# This file lives under `spec/rigor/environment` because that is what CI's "RBS compatibility (RBS 3.x)" job runs.
require "spec_helper"

RSpec.describe "Ruby 4.1 core overlay (#1691, #1718)" do
  # Whether the running rbs declares the additions itself. `class.rbs` loads on every line, because rbs 4.4.0 declares
  # `descendants` on `Module` only; so does `object_space.rbs`, whose keyword 4.4.0 does not declare.
  upstream_line = Gem::Version.new(RBS::VERSION) >= Gem::Version.new("4.4")
  every_line = %w[class.rbs].freeze
  # Issue #4189 — the files whose method rbs 4.4.0 declares too narrowly, and the overlay that adds an arm to it.
  widened = { "io_buffer.rbs" => "io_buffer_rbs44.rbs" }.freeze

  # `[class, kind, methods, overlay file, whether that file loads on this line, the overlay that widens rbs's own
  # declaration on this line]` for every declaration the 4.1 entries add.
  declarations = [
    ["Integer", :instance, %i[bit_count], "integer.rbs"],
    ["String", :instance,
     %i[bit_get bit_set? bit_set bit_clear bit_flip bit_put bit_index bit_count bitwise_not bitwise_not!
        bitwise_and bitwise_and! bitwise_or bitwise_or! bitwise_xor bitwise_xor!], "string.rbs"],
    ["Range", :instance, %i[clamp], "range_clamp.rbs"],
    ["MatchData", :instance, %i[integer_at], "match_data.rbs"],
    ["Module", :instance, %i[descendants autoload_relative], "module.rbs"],
    ["Class", :instance, %i[descendants], "class.rbs"],
    ["Kernel", :instance, %i[autoload_relative], "kernel.rbs"],
    ["Kernel", :singleton, %i[autoload_relative], "kernel.rbs"],
    ["RBS::Unnamed::ENVClass", :instance, %i[fetch_values], "env.rbs"],
    ["Thread::Backtrace::Location", :instance, %i[source_range], "source_range.rbs"],
    ["Proc", :instance, %i[source_range], "source_range.rbs"],
    ["Method", :instance, %i[source_range], "source_range.rbs"],
    ["UnboundMethod", :instance, %i[source_range], "source_range.rbs"],
    ["IO::Buffer", :instance, %i[bit_count], "io_buffer.rbs"],
    ["Thread::Monitor", :instance,
     %i[enter exit mon_check_owner mon_locked? mon_owned?
        new_cond synchronize try_enter wait_for_cond], "monitor.rbs"],
    ["Ruby::SourceRange", :instance,
     %i[path absolute_path start_line start_column end_line end_column], "source_range.rbs"]
  ].map do |row|
    from_overlay = !upstream_line || every_line.include?(row.last)
    [*row, from_overlay, (widened[row.last] unless from_overlay)]
  end.freeze

  def definition(loader, class_name, kind)
    kind == :instance ? loader.instance_definition(class_name) : loader.singleton_definition(class_name)
  end

  def rbs_declares_additions?
    Gem::Version.new(RBS::VERSION) >= Gem::Version.new("4.4")
  end

  def declaring_files(method)
    method.defs.map { |d| d.member.location.buffer.name.to_s }.uniq
  end

  describe "the bundled environment" do
    let(:loader) { Rigor::Environment::RbsLoader.new(libraries: []) }

    declarations.each do |class_name, kind, methods, file, from_overlay, widening|
      it "declares #{class_name} #{kind} #{methods.join(', ')} from #{from_overlay ? file : 'rbs itself'}" do
        methods_table = definition(loader, class_name, kind)&.methods
        expect(methods_table).not_to be_nil, "#{class_name} did not build"

        methods.each do |name|
          expect(methods_table[name]).not_to be_nil, "#{class_name}##{name} is not declared"
          expected = from_overlay ? end_with("/data/core_overlay/#{file}") : a_string_matching(%r{/rbs-[^/]+/core/})
          expected = [expected]
          expected << end_with("/data/core_overlay/#{widening}") if widening
          expect(declaring_files(methods_table[name])).to match_array(expected)
        end
      end
    end

    # The `Kernel` include is the one that can cycle: `Object` includes `Kernel`, so a module `Kernel` includes
    # whose self type is the default `Object` is a `RecursiveAncestorError` for `Object` and every class under it.
    it "keeps Object and BasicObject buildable" do
      expect(loader.instance_definition("Object")&.methods).to include(:autoload_relative, :puts)
      expect(loader.instance_definition("BasicObject")).not_to be_nil
    end

    # Which files loaded, rather than which `def` won: rbs's own `def` overrides an included module's method whether
    # or not the overlay file is there, so the examples above pass with a file that should have stood down.
    it "loads a 4.1 file only where rbs does not declare what it holds" do
      env = Rigor::Environment::RbsLoader.build_env_for(libraries: [], signature_paths: [])
      buffers = env.class_decls.each_value.flat_map do |entry|
        Rigor::Environment::RbsLoader.entry_declarations(entry).map { |decl| decl.location.buffer.name.to_s }
      end
      loaded = buffers.grep(%r{/data/core_overlay/}).to_set { |name| File.basename(name) }
      gated = %w[env.rbs errors.rbs gc.rbs integer.rbs io_buffer.rbs kernel.rbs match_data.rbs module.rbs
                 monitor.rbs proc.rbs range_clamp.rbs source_range.rbs string.rbs]

      expect(loaded).to include("class.rbs", "object_space.rbs", "range.rbs", "io_buffer_offsets.rbs")
      expect(loaded & gated).to eq(rbs_declares_additions? ? Set[] : gated.to_set)
      arms = %w[io_buffer_rbs44.rbs proc_rbs44.rbs]
      expect(loaded & arms).to eq(rbs_declares_additions? ? arms.to_set : Set[])
    end

    # Issue #4396 — rbs 4.4.0 declares the nine core methods itself. The five `monitor`-library aliases
    # (`mon_enter`, `mon_exit`, `mon_synchronize`, `mon_try_enter`, `try_mon_enter`) come from the overlay
    # on older lines and from stdlib `monitor` once it loads, so under `libraries: []` they resolve only
    # where the overlay loads.
    unless upstream_line
      it "declares the monitor-library aliases from the overlay on rbs < 4.4" do
        methods = loader.instance_definition("Thread::Monitor")&.methods
        expect(methods).not_to be_nil, "Thread::Monitor did not build"

        %i[mon_enter mon_exit mon_synchronize mon_try_enter try_mon_enter].each do |name|
          expect(methods[name]).not_to be_nil, "Thread::Monitor##{name} is not declared"
          expect(declaring_files(methods[name])).to all(end_with("/data/core_overlay/monitor.rbs"))
        end
      end
    end

    it "leaves the monitor-library aliases unknown without the library on rbs 4.4", if: upstream_line do
      methods = loader.instance_definition("Thread::Monitor")&.methods
      expect(methods).not_to be_nil, "Thread::Monitor did not build"

      %i[mon_enter mon_exit mon_synchronize mon_try_enter try_mon_enter].each do |name|
        expect(methods[name]).to be_nil, "Thread::Monitor##{name} should come from stdlib monitor, not core"
      end
    end

    # Issue #4189 — the arm prepended to rbs 4.4.0's declaration. The first one wins the selection, so the order is
    # part of the pin; `Proc#refined`'s is in `proc_refined_spec.rb`.
    it "takes a nil offset or length on IO::Buffer#bit_count on rbs 4.4", if: upstream_line do
      expect(loader.instance_definition("IO::Buffer").methods[:bit_count].method_types.map(&:to_s)).to eq(
        ["(?::Integer | ::NilClass offset, ?::Integer | ::NilClass length) -> ::Integer",
         "(?::Integer offset, ?::Integer length) -> ::Integer"]
      )
    end

    # #1718. `global:` is an optional keyword, so the arity rule still reads these methods; `scope:` is required, so
    # a call without it still selects the upstream `GC.stat` arms. rbs 4.4.0 declares preview2's `process:` instead.
    it "has the global: keyword and GC.stat's own keyword on the GC and ObjectSpace overloads" do
      keyword_arms = lambda do |definition, name, keyword, required:|
        definition.methods[name].method_types.select do |method_type|
          keywords = required ? method_type.type.required_keywords : method_type.type.optional_keywords
          keywords.key?(keyword)
        end
      end
      gc = loader.singleton_definition("GC")
      expect(keyword_arms.call(gc, :start, :global, required: false).size).to eq(1)
      stat_keyword = rbs_declares_additions? ? :process : :scope
      expect(keyword_arms.call(gc, :stat, stat_keyword, required: true).size).to eq(2)
      expect(gc.methods[:stat].method_types.size).to be > 1
      [
        loader.instance_definition("GC"), loader.singleton_definition("ObjectSpace"),
        loader.instance_definition("ObjectSpace")
      ].each do |definition|
        expect(keyword_arms.call(definition, :garbage_collect, :global, required: false).size).to eq(1)
      end
    end

    it "adds the three-argument method_defined? and the Hash form of tr / tr! to the upstream overloads" do
      method_defined = loader.instance_definition("Module").methods[:method_defined?]
      arities = method_defined.method_types.flat_map do |method_type|
        required = method_type.type.required_positionals.size
        (required..(required + method_type.type.optional_positionals.size)).to_a
      end
      expect(arities).to include(1, 2, 3)

      string = loader.instance_definition("String").methods
      %i[tr tr!].each do |name|
        overloads = string[name].method_types.map(&:to_s)
        expect(overloads).to include(a_string_including("Hash[")).and(have_attributes(size: 2))
      end
    end
  end

  # A direct declaration from elsewhere — what a later rbs release or a project `sig/` written for Steep carries —
  # overrides the overlay's module method instead of colliding with it. Only a method the overlay supplies on the
  # running line is asked: against a method rbs declares, a second direct `def` is a duplicate whoever wrote the first.
  describe "a direct declaration of the same methods" do
    let(:sig_dir) { Dir.mktmpdir("rigor-ruby41-overlay-") }

    after { FileUtils.remove_entry(sig_dir) }

    def loader_with(signature)
      File.write(File.join(sig_dir, "ruby41.rbs"), signature)
      Rigor::Environment::RbsLoader.new(libraries: [], signature_paths: [sig_dir])
    end

    kernel = "module Kernel\n  def self?.autoload_relative: (Symbol const, String filename) -> nil\nend\n"
    # `[class, kind, method, overlay file, signature]`.
    [
      ["Integer", :instance, :bit_count, "integer.rbs", "class Integer\n  def bit_count: () -> Integer\nend\n"],
      ["String", :instance, :bitwise_and, "string.rbs",
       "class String\n  def bitwise_and: (String other) -> String\nend\n"],
      ["Range", :instance, :clamp, "range_clamp.rbs",
       "class Range[out Elem]\n  def clamp: (untyped min, untyped max) -> Range[Elem]\nend\n"],
      ["Kernel", :instance, :autoload_relative, "kernel.rbs", kernel],
      ["Kernel", :singleton, :autoload_relative, "kernel.rbs", kernel],
      ["Module", :instance, :descendants, "module.rbs", "class Module\n  def descendants: () -> Array[Module]\nend\n"],
      ["Class", :instance, :descendants, "class.rbs", "class Class\n  def descendants: () -> Array[Class]\nend\n"],
      ["Ruby::SourceRange", :instance, :path, "source_range.rbs",
       "module Ruby\n  class SourceRange < Object\n    def path: () -> String\n  end\nend\n"],
      ["IO::Buffer", :instance, :bit_count, "io_buffer.rbs",
       "class IO::Buffer\n  def bit_count: () -> Integer\nend\n"],
      ["Thread::Monitor", :instance, :synchronize, "monitor.rbs",
       "class Thread::Monitor\n  def synchronize: [T] () { () -> T } -> T\nend\n"]
    ].each do |class_name, kind, name, file, signature|
      next if upstream_line && !every_line.include?(file)

      it "builds #{class_name} and answers #{kind} #{name} from the direct declaration" do
        methods_table = definition(loader_with(signature), class_name, kind)&.methods
        expect(methods_table).not_to be_nil, "#{class_name} did not build"
        expect(declaring_files(methods_table[name])).to contain_exactly(end_with("ruby41.rbs"))
      end
    end

    unless upstream_line
      it "still answers the overlay's other methods on an overridden class" do
        loader = loader_with("class String\n  def bitwise_and: (String other) -> String\nend\n" \
                             "module Ruby\n  class SourceRange < Object\n    def path: () -> String\n  end\nend\n")
        expect(loader.instance_definition("String").methods).to include(:bitwise_or, :bit_get)
        expect(loader.instance_definition("Ruby::SourceRange").methods).to include(:start_line)
      end
    end
  end
end
