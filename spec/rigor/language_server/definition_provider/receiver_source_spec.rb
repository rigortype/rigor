# frozen_string_literal: true

require "spec_helper"
require "rigor/language_server"

# #143 S4 (issue #3564) — the text half of the typed lane's receiver test: a project file that widens an instance
# variable. The rest is end to end in `typed_lane_spec.rb`.
RSpec.describe Rigor::LanguageServer::DefinitionProvider::ReceiverSource do
  let(:files) { Struct.new(:texts) { def bytes_of(path) = texts[path] } }

  def source(texts)
    described_class.new(root: nil, index: nil, scope: nil, sites: nil, files: files.new(texts),
                        fold_paths: texts.keys)
  end

  it "reads a file that names the variable as the receiver or the argument of a widening call" do
    widened = ["@c.send(:extend, M)", "M.send(:extend_object, @c)", "@c.extend(M)", "def @c.greet = 1",
               "class << @c\nend", "@c.public_send(name, M)", "@c.singleton_class.include(M)", "M.extend_object(@c)",
               "@c.method(:extend).call(M)", "@c.send(:public_send, :extend, M)",
               "Kernel.instance_method(:extend).bind_call(@c, M)", "M.method(:extend_object).call(@c)"]

    expect(widened.map { |text| source("a.rb" => "#{text}\n").ivar_widened?(:@c) }).to all(be(true))
  end

  it "reads no other variable, no other call and no mere mention, and a file it cannot read as widening" do
    others = ["@cx.extend(M)", "@d.extend(M)", "@c.send(:greet)", "@c.greet", "x = @c", "@c.method(:greet).call(M)"]

    expect(others.map { |text| source("a.rb" => "#{text}\n").ivar_widened?(:@c) }).to all(be(false))
    expect(source("a.rb" => nil).ivar_widened?(:@c)).to be(true)
  end
end
