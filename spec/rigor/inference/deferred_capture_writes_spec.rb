# frozen_string_literal: true

require "spec_helper"

# Issue #3759 — a closure that may run later reads a captured local its frame writes after the closure as
# `Dynamic[top]` (`Rigor::Inference::DeferredCaptureWrites`), so a late-bound callback draws no report. A local
# with no later write, and the block of an iterator, keep the creation-time binding.
RSpec.describe "a deferred closure's captured locals written after it", type: :runner do
  def reported(source)
    analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source})).diagnostics.filter_map do |diagnostic|
      if diagnostic.rule.to_s == "call.undefined-method" || diagnostic.message.start_with?("dump_type")
        diagnostic.message
      end
    end
  end

  it "reports nothing for a proc whose callback local is assigned after it (the reported witness)" do
    expect(reported(<<~RUBY)).to eq([])
      def later
        cb = nil
        run = proc { cb.call }
        cb = -> { :ok }
        run.call
      end
    RUBY
  end

  it "reads the later-written local as Dynamic[top] in a ->, lambda and proc body" do
    %w[-> lambda proc].each do |opener|
      expect(reported(<<~RUBY)).to eq(["dump_type: Dynamic[top]"]), opener
        def later_obj
          handler = nil
          hook = #{opener} { dump_type(handler) }
          handler = "ok"
          hook.call
        end
      RUBY
    end
  end

  it "counts a write that lands once the closure exists, and one in a top-level script" do
    expect(reported("def m\n  cb = nil\n  cb = proc { dump_type(cb) }\nend\n")).to eq(["dump_type: Dynamic[top]"])
    expect(reported("h = nil\nf = -> { dump_type(h) }\nh = 1\nf.call\n")).to eq(["dump_type: Dynamic[top]"])
  end

  it "counts a multiple assignment's target as a later write" do
    expect(reported("def m\n  cb = nil\n  run = proc { dump_type(cb) }\n  cb, other = 1, 2\n  [run, other]\nend\n"))
      .to eq(["dump_type: Dynamic[top]"])
  end

  it "counts a rescue reference as a later write" do
    expect(reported(<<~RUBY)).to eq(["dump_type: Dynamic[top]"])
      def m
        e = nil
        show = -> { dump_type(e) }
        begin
          raise "x"
        rescue => e
          show
        end
      end
    RUBY
  end

  it "widens the block of a call that may keep it" do
    expect(reported(<<~RUBY)).to eq(["dump_type: Dynamic[top]"])
      def register(&blk) = blk
      def m
        h = nil
        register { dump_type(h) }
        h = "x"
      end
    RUBY
  end

  it "widens the block of an iterator name whose receiver keeps it, such as a lazy enumerator's map" do
    expect(reported(<<~RUBY)).to eq(["dump_type: Dynamic[top]"])
      def m
        h = nil
        e = [1].lazy.map { dump_type(h) }
        h = "x"
        e.to_a
      end
    RUBY
  end

  it "keeps the creation-time binding with no later write (positive control)" do
    expect(reported("def m\n  cb = nil\n  proc { cb.call }.call\nend\n"))
      .to eq(["undefined method `call' for nil"])
  end

  it "keeps the creation-time binding in an iterator's block, which runs before the later write" do
    expect(reported("def m\n  h = nil\n  [1].map { dump_type(h) }\n  h = \"x\"\nend\n")).to eq(["dump_type: nil"])
  end

  it "does not count a write in a nested def, which is another frame's local" do
    expect(reported(<<~RUBY)).to eq(["dump_type: nil"])
      def m
        h = nil
        f = -> { dump_type(h) }
        def inner
          h = "x"
        end
        f
      end
    RUBY
  end
end
