# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require_relative "../../tool/ivar_nil_census"

# #4011 — the census's source half: which construction paths a class that writes an ivar defines, read from the text.
# The gate half runs the engine over a corpus and is not exercised here.
RSpec.describe IvarNilCensus do
  def paths(source)
    Dir.mktmpdir do |dir|
      file = File.join(dir, "a.rb")
      File.write(file, source)
      described_class.construction_paths([file])
    end
  end

  it "counts each construction path of a class that writes an ivar in a def" do
    source = <<~RUBY
      class H
        def initialize = @k = 1
        def initialize_copy(o) = super
        def self.build = allocate
        def self.make = new
      end
      class Plain
        def initialize = @x = 1
      end
    RUBY

    expect(paths(source)).to eq(
      "ivar_classes" => 2, "more_than_initialize" => 1,
      "by_path" => { "allocate" => 1, "factory_new" => 1, "initialize" => 2, "initialize_copy" => 1 }
    )
  end

  it "leaves out a class that writes no ivar in a def, and names a nested class by its nesting" do
    source = <<~RUBY
      module M
        class N
          def self.make = new
          def go = @n = 1
        end
      end
      class Quiet
        def initialize = puts(1)
      end
    RUBY

    expect(paths(source)).to eq("ivar_classes" => 1, "more_than_initialize" => 1, "by_path" => { "factory_new" => 1 })
  end

  it "reads a `class << self` def as a singleton method, and counts only a call on the class itself" do
    source = <<~RUBY
      class K
        class << self
          def build = allocate
          def other = Thing.new
        end
        def initialize = @k = 1
      end
      class L
        class << obj
          def initialize = @x = 1
        end
        def self.make = Other.allocate
        def String.q = @y = 1
        def go = @l = 1
      end
    RUBY

    expect(paths(source)).to eq("ivar_classes" => 2, "more_than_initialize" => 1,
                                "by_path" => { "allocate" => 1, "initialize" => 1 })
  end

  it "does not take a nested def's write or call for its enclosing def's" do
    source = "class K\ndef self.make\ndef inner = new\nend\ndef go\ndef inner2 = @x = 1\nend\nend\n"

    expect(paths(source)).to eq("ivar_classes" => 0, "more_than_initialize" => 0, "by_path" => {})
  end
end
