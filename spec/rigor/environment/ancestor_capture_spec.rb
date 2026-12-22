# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

# Issue #4081 — a method's own type variable that an ancestor's substitution put the class's name under is renamed
# apart, or read as `untyped` where it cannot be. The end-to-end rows are in
# `spec/integration/fixtures/method_type_var_shadowing/`.
RSpec.describe Rigor::Environment::AncestorCapture do
  let(:dir) { Dir.mktmpdir }
  let(:loader) do
    File.write(File.join(dir, "capture.rbs"), rbs)
    Rigor::Environment::RbsLoader.new(signature_paths: [dir])
  end
  let(:rbs) do
    <<~RBS
      module CapturePick[A]
        def pick: [U] (A) -> [A, U]
        def bounded: [U, V < Numeric] (U, V) -> [A, U, V]
        def taken: [U, U_own] (A, U_own) -> [A, U, U_own]
      end

      class CaptureHost[U]
        include CapturePick[U]
      end

      class CapturePlain[Q]
        include CapturePick[Q]
      end

      # The module's parameter is spelled differently in the reopening that declares the member.
      module CaptureReopened[A]
      end

      module CaptureReopened[B]
        def reopened: [U] (B) -> [B, U]
      end

      class CaptureReopenedHost[U]
        include CaptureReopened[U]
      end

      interface _CapturePick[A]
        def pick: [U] (A) -> [A, U]
      end

      interface _CaptureSubPick[U]
        include _CapturePick[U]
      end

      module CaptureViaInterface[A]
        include _CapturePick[A]
      end

      class CaptureInterfaceHost[U]
        include CaptureViaInterface[U]
      end

      class CaptureBase[X]
        include CapturePick[Integer]
      end

      # `CapturePick` is an ancestor twice, with two argument lists.
      class CaptureTwice[U] < CaptureBase[U]
        include CapturePick[U]
      end

      class CaptureCtor[T]
        def initialize: [T] (T) -> void
      end
    RBS
  end

  after { FileUtils.remove_entry(dir) }

  def types(definition_method) = definition_method.method_types.map(&:to_s)

  def instance(class_name, name) = types(loader.instance_method(class_name: class_name, method_name: name))

  it "renames the method's variable and keeps the class's argument" do
    expect(instance("CaptureHost", :pick)).to eq(["[U_own] (U) -> [ U, U_own ]"])
  end

  it "keeps a bound on a variable beside the renamed one" do
    expect(instance("CaptureHost", :bounded))
      .to eq(["[U_own, V < ::Numeric] (U_own, V) -> [ U, U_own, V ]"])
  end

  it "picks a fresh name the declaration does not already use" do
    expect(instance("CaptureHost", :taken)).to eq(["[U_own_, U_own] (U, U_own) -> [ U, U_own_, U_own ]"])
  end

  it "answers the built method itself when nothing was captured" do
    built = loader.instance_definition("CapturePlain").methods[:pick]

    expect(loader.instance_method(class_name: "CapturePlain", method_name: :pick)).to equal(built)
  end

  it "substitutes the parameters a reopening declaration spells" do
    expect(instance("CaptureReopenedHost", :reopened)).to eq(["[U_own] (U) -> [ U, U_own ]"])
  end

  it "reads the captured name as untyped through an interface mixin, which is no class ancestor" do
    expect(instance("CaptureInterfaceHost", :pick)).to eq(["(untyped) -> [ untyped, untyped ]"])
  end

  it "reads the captured name as untyped where the module is an ancestor with two argument lists" do
    expect(instance("CaptureTwice", :pick)).to eq(["(untyped) -> [ untyped, untyped ]"])
  end

  it "reads the captured name as untyped on an interface's member" do
    expect(types(loader.interface_method("_CaptureSubPick", :pick))).to eq(["(untyped) -> [ untyped, untyped ]"])
  end

  it "leaves `.new`, whose collision the builder renames itself" do
    built = loader.singleton_definition("CaptureCtor").methods[:new]

    expect(loader.singleton_method(class_name: "CaptureCtor", method_name: :new)).to equal(built)
  end

  it "answers nil for a method the class does not declare" do
    expect(loader.instance_method(class_name: "CaptureHost", method_name: :nothing_here)).to be_nil
  end
end
