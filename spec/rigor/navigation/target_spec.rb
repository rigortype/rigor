# frozen_string_literal: true

require "rigor/navigation"

RSpec.describe Rigor::Navigation::Target do
  def parsed(argument) = described_class.parse(argument).to_h

  it "reads FILE:LINE:COL as a position, a colon in the path included" do
    expect(parsed("lib/a.rb:3:7")).to eq(file: "lib/a.rb", line: 3, column: 7)
    expect(parsed("c:/a.rb:3:7")).to eq(file: "c:/a.rb", line: 3, column: 7)
  end

  it "reads a constant, an instance method and a singleton method" do
    expect(parsed("::Foo::Bar")).to eq(class_name: "Foo::Bar", rooted: true, method_name: nil, side: nil)
    expect(parsed("Foo#bar?")).to include(class_name: "Foo", method_name: "bar?", side: :instance)
    expect(parsed("Foo::Bar.baz")).to include(class_name: "Foo::Bar", method_name: "baz", side: :singleton)
  end

  it "reads operator method names" do
    %w[== [] []= <=> ! +@ <<].each do |name|
      expect(parsed("Foo##{name}")).to include(method_name: name)
    end
  end

  it "asks for a column where a position names only a line" do
    expect { parsed("lib/a.rb:3") }.to raise_error(described_class::Error, /expected FILE:LINE:COL/)
  end

  it "rejects what is neither" do
    ["foo", "Foo#", "Foo bar"].each do |argument|
      expect { parsed(argument) }.to raise_error(described_class::Error)
    end
  end
end
