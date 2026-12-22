# frozen_string_literal: true

# Issue #4141 — `module M : singleton(X)` is valid RBS whose self type has no `args`, and both walks over a
# module's self types called it, so one such signature aborted every run.

require "spec_helper"
require "fileutils"
require "tmpdir"

RSpec.describe "a module with a singleton self type" do # rubocop:disable RSpec/DescribeClass
  # `Module::SingletonSelf` is new in rbs 4.3; an older rbs cannot parse the signature at all.
  before { skip "requires rbs 4.3+" unless RBS::AST::Declarations::Module.const_defined?(:SingletonSelf) }

  let(:root) do
    Dir.mktmpdir("rigor-singleton-self-").tap do |dir|
      FileUtils.mkdir_p(File.join(dir, "sig"))
      File.write(File.join(dir, "sig", "a.rbs"), <<~RBS)
        class Base
          def self.make: () -> Integer
        end

        module Ext : singleton(Base)
          def extra: () -> Integer
        end

        class Sub < Base
          extend Ext
        end

        module Listed : Array[Missing::Element]
        end
      RBS
      File.write(File.join(dir, "app.rb"), <<~RUBY)
        module Ext
          def go
            make.succ
            self.make.succ
          end
        end

        Sub.extra.succ
        Sub.make.succ
        Sub.nope_on_sub
      RUBY
      File.write(File.join(dir, "control.rb"), "\"c\".nope_control\n")
    end
  end

  after { FileUtils.rm_rf(root) }

  it "checks the project, resolving the singleton's methods and reporting the errors elsewhere" do
    result = Dir.chdir(root) do
      configuration = Rigor::Configuration.new("signature_paths" => ["sig"])
      guarded_run(Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil), %w[app.rb control.rb])
    end

    expect(result.diagnostics.map { |d| [d.path, d.rule, d.method_name] })
      .to contain_exactly(["app.rb", "call.undefined-method", "nope_on_sub"],
                          ["control.rb", "call.undefined-method", "nope_control"])
  end

  it "resolves a method of the singleton on the module, and still stubs a missing self type argument" do
    loader = Rigor::Environment.for_project(root: root).rbs_loader

    expect(loader.instance_method(class_name: "Ext", method_name: :make)&.method_types&.map(&:to_s))
      .to eq(["() -> ::Integer"])
    expect(loader.synthesized_type_names).to include("Missing::Element")
  end
end
