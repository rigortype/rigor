# frozen_string_literal: true

require "tmpdir"

# Issue #4400 — Ruby 4.1's `openssl` additions: `OpenSSL::PKey::PKey#encapsulate`
# / `#decapsulate` (ruby/openssl#1062) and `OpenSSL::HPKE` (ruby/openssl#1061).
#
# No rbs release through 4.3 declares them in `stdlib/openssl/0/openssl.rbs`, so
# projects loading `openssl` hit `call.undefined-method` on `OpenSSL::PKey::PKey`
# subclasses and typed `OpenSSL::HPKE` as `Dynamic[top]`.
# `data/core_overlay/openssl.rbs` declares them on `RigorCoreOverlay` modules
# included/extended by the classes and modules, gated on both `libraries: ["openssl"]`
# (`CoreOverlayTables::LIBRARY_SUPPLEMENT_CORE_OVERLAYS`) and `rbs < 4.4`
# (`CoreOverlayTables::RBS_LINE_CORE_OVERLAYS`).
#
# Every inference example pins the resolved TYPE next to zero diagnostics. A
# duplicate declaration collapses the class to `Dynamic[top]`, which reports
# nothing, so an absence-only assertion would pass on the wreck (#672).
#
# This file lives under `spec/rigor/environment` because that is what CI's
# "RBS compatibility (RBS 3.x)" job runs.
require "spec_helper"

RSpec.describe "core overlay — Ruby 4.1 OpenSSL PQC and HPKE (#4400)" do
  # Whether the running rbs declares these entries in stdlib/openssl itself (rbs 4.4+).
  def upstream_declares?
    Gem::Version.new(RBS::VERSION) >= Gem::Version.new("4.4")
  end

  def run_source(source, libraries: ["openssl"])
    Dir.mktmpdir("rigor-openssl-overlay-") do |dir|
      File.write(File.join(dir, "code.rb"), source)
      Dir.chdir(dir) do
        configuration = Rigor::Configuration.new(
          "paths" => [File.join(dir, "code.rb")],
          "libraries" => libraries
        )
        guarded_run(Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil))
      end
    end
  end

  def dumps(result)
    result.diagnostics.select { |d| d.qualified_rule == "dump.type" }.map { |d| d.message.sub("dump_type: ", "") }
  end

  def call_rules(result)
    result.diagnostics.map(&:qualified_rule).grep(/\Acall\./)
  end

  describe "the RBS definition" do
    def loader(libraries)
      Rigor::Environment::RbsLoader.new(libraries: libraries)
    end

    it "does not load the overlay or synthesize OpenSSL when openssl is not loaded" do
      narrow = loader([])

      expect(narrow.class_known?("OpenSSL")).to be(false)
      expect(narrow.class_known?("OpenSSL::HPKE")).to be(false)
      expect(narrow.instance_definition("OpenSSL::PKey::PKey")).to be_nil
    end

    it "declares encapsulate, decapsulate, and OpenSSL::HPKE from the overlay (or rbs 4.4+)" do
      loaded = loader(["openssl"])
      pkey_methods = loaded.instance_definition("OpenSSL::PKey::PKey")&.methods
      hpke_singleton = loaded.singleton_definition("OpenSSL::HPKE")&.methods
      hpke_instance = loaded.instance_definition("OpenSSL::HPKE")&.methods
      error_definition = loaded.instance_definition("OpenSSL::HPKE::HPKEError")
      expect(error_definition).not_to be_nil
      error_ancestors = error_definition.ancestors.ancestors.map { |a| a.name.to_s }

      expect(pkey_methods).not_to be_nil
      expect(hpke_singleton).not_to be_nil
      expect(hpke_instance[:keygen]).not_to be_nil
      expect(hpke_instance[:keygen].private?).to be(true)
      expect(hpke_singleton[:keygen].public?).to be(true)
      expect(error_ancestors).to include("::OpenSSL::OpenSSLError")

      if upstream_declares?
        expect(pkey_methods[:encapsulate]&.defined_in.to_s).to eq("::OpenSSL::PKey::PKey")
        expect(pkey_methods[:decapsulate]&.defined_in.to_s).to eq("::OpenSSL::PKey::PKey")
        expect(hpke_singleton[:keygen]&.defined_in.to_s).to eq("::OpenSSL::HPKE")
      else
        expect(pkey_methods[:encapsulate]&.defined_in.to_s).to eq("::RigorCoreOverlay::Ruby41OpenSSLPKey")
        expect(pkey_methods[:decapsulate]&.defined_in.to_s).to eq("::RigorCoreOverlay::Ruby41OpenSSLPKey")
        expect(hpke_singleton[:keygen]&.defined_in.to_s).to eq("::RigorCoreOverlay::Ruby41OpenSSLHPKESingleton")
        expect(pkey_methods[:encapsulate].defs.map { |d| d.member.location.buffer.name.to_s })
          .to all(end_with("data/core_overlay/openssl.rbs"))
      end
    end

    it "stands down under rbs 4.4+ in CoreOverlayTables and loaded env" do
      expect(loader(["openssl"]).class_known?("RigorCoreOverlay::Ruby41OpenSSLPKey")).to be(!upstream_declares?)
      tables = Rigor::Environment::CoreOverlayTables
      overlay = Pathname.new(File.expand_path("../../../data/core_overlay/openssl.rbs", __dir__))
      stub_const("::RBS::VERSION", "4.3.0")
      expect(tables.loads?(overlay, Set["openssl"])).to be(true)
      stub_const("::RBS::VERSION", "4.4.0")
      expect(tables.loads?(overlay, Set["openssl"])).to be(false)
    end
  end

  describe "a project sig/ that declares the same methods directly" do
    let(:sig_dir) { Dir.mktmpdir("rigor-openssl-override-") }

    after { FileUtils.remove_entry(sig_dir) }

    it "lets a project sig/ override encapsulate without a DuplicatedMethodDefinitionError" do
      skip "rbs 4.4+ declares encapsulate directly on OpenSSL::PKey::PKey" if upstream_declares?

      File.write(File.join(sig_dir, "openssl_override.rbs"), <<~RBS)
        class OpenSSL::PKey::PKey
          def encapsulate: () -> Integer
        end
      RBS

      loaded = Rigor::Environment::RbsLoader.new(libraries: ["openssl"], signature_paths: [sig_dir])
      definition = loaded.instance_definition("OpenSSL::PKey::PKey")

      expect(definition).not_to be_nil, "OpenSSL::PKey::PKey did not build"
      expect(definition.methods[:encapsulate].method_types.map(&:to_s)).to eq(["() -> ::Integer"])
    end
  end

  describe "inference with libraries: [\"openssl\"]" do
    it "types OpenSSL::PKey::RSA#encapsulate and #decapsulate with zero call diagnostics" do
      result = run_source(<<~RUBY)
        pk = OpenSSL::PKey::RSA.new(2048)
        Rigor.dump_type(pk.encapsulate)
        Rigor.dump_type(pk.decapsulate("enc"))
      RUBY

      expect(call_rules(result)).to be_empty
      expect(dumps(result)).to eq(["[String, String]", "String"])
    end

    it "types OpenSSL::HPKE::Suite, .keygen, and HPKEError with zero call diagnostics" do
      result = run_source(<<~RUBY)
        suite_s = OpenSSL::HPKE::Suite.new("X25519", "hkdf-sha256", "aes-128-gcm")
        suite_i = OpenSSL::HPKE::Suite.new(0x0020, 0x0001, 0x0001)
        Rigor.dump_type(suite_s)
        Rigor.dump_type(suite_i)
        Rigor.dump_type(suite_s.kem_id)
        Rigor.dump_type(suite_s.kdf_id)
        Rigor.dump_type(suite_s.aead_id)
        Rigor.dump_type(OpenSSL::HPKE.keygen(suite_s))
        Rigor.dump_type(OpenSSL::HPKE::HPKEError.new("boom"))
      RUBY

      expect(call_rules(result)).to be_empty
      expect(dumps(result)).to eq(
        ["OpenSSL::HPKE::Suite", "OpenSSL::HPKE::Suite", "Integer", "Integer", "Integer",
         "OpenSSL::PKey::PKey", "OpenSSL::HPKE::HPKEError"]
      )
    end

    it "types OpenSSL::HPKE::Context Sender and Receiver with zero call diagnostics" do
      result = run_source(<<~RUBY)
        suite = OpenSSL::HPKE::Suite.new("X25519", "hkdf-sha256", "aes-128-gcm")
        sender = OpenSSL::HPKE::Context::Sender.new(suite)
        receiver = OpenSSL::HPKE::Context::Receiver.new(suite)
        enc = sender.encap("pub", "info")
        ct = sender.seal("aad", "hi")
        Rigor.dump_type(sender)
        Rigor.dump_type(receiver)
        Rigor.dump_type(enc)
        Rigor.dump_type(ct)
        Rigor.dump_type(receiver.decap(enc, OpenSSL::HPKE.keygen(suite), "info"))
        Rigor.dump_type(receiver.open("aad", ct))
        Rigor.dump_type(sender.export(32, "label"))
        Rigor.dump_type(receiver.export(32, "label"))
      RUBY

      expect(call_rules(result)).to be_empty
      expect(dumps(result)).to eq(
        ["OpenSSL::HPKE::Context::Sender", "OpenSSL::HPKE::Context::Receiver",
         "String", "String", "true", "String", "String", "String"]
      )
    end

    it "still reports misspelled methods on OpenSSL::PKey::RSA and OpenSSL::HPKE" do
      result = run_source(<<~RUBY)
        pk = OpenSSL::PKey::RSA.new(2048)
        pk.encapsualte
        suite = OpenSSL::HPKE::Suite.new("X25519", "hkdf-sha256", "aes-128-gcm")
        suite.kem_idd
        OpenSSL::HPKE.keyegn(suite)
        sender = OpenSSL::HPKE::Context::Sender.new(suite)
        sender.encapp("pub", "info")
        receiver = OpenSSL::HPKE::Context::Receiver.new(suite)
        receiver.decapp("enc", OpenSSL::HPKE.keygen(suite), "info")
      RUBY

      messages = result.diagnostics.select { |d| d.qualified_rule == "call.undefined-method" }.map(&:message)
      expect(messages).to include(
        a_string_including("encapsualte"),
        a_string_including("kem_idd"),
        a_string_including("keyegn"),
        a_string_including("encapp"),
        a_string_including("decapp")
      )
    end
  end
end
