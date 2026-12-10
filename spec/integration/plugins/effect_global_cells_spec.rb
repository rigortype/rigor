# frozen_string_literal: true

require "spec_helper"

ROOT_FOR_CELLS = File.expand_path("../../..", __dir__)
%w[rigor-actionpack rigor-rails-i18n rigor-activesupport-core-ext].each do |plugin|
  lib = File.join(ROOT_FOR_CELLS, "plugins", plugin, "lib")
  $LOAD_PATH.unshift(lib) unless $LOAD_PATH.include?(lib)
  require plugin
end

# ADR-103 WD22 pins: every row the ruling moved, by its labels, so a row that drifts back to a bare root
# or to `writes-this` fails here rather than only in a report nobody reads.
RSpec.describe "the named global-state cells and Rails' request-state labels (ADR-103 WD22)" do
  def labels_of(effects, receiver, method)
    rows = effects.attributions.select { |a| a.receiver.to_s == receiver && a.method.to_s == method.to_s }
    raise "no row for #{receiver}##{method}" if rows.empty?

    rows.map { |row| row.labels.map(&:to_s).sort }.uniq
  end

  describe "rigor-actionpack" do
    let(:effects) { Rigor::Plugin::Actionpack::Effects }
    let(:controller) { "ActionController::Base" }

    it "labels the status-only response writers writes-global.headers" do
      %w[redirect_to redirect_back redirect_back_or_to head].each do |selector|
        expect(labels_of(effects, controller, selector)).to eq([%w[rails.response.write writes-global.headers]])
      end
    end

    it "labels a body writer io.output.buffer and writes-global.headers" do
      expect(labels_of(effects, controller, "render"))
        .to eq([%w[io.output.buffer rails.response.write writes-global.headers]])
      expect(labels_of(effects, controller, "send_data"))
        .to eq([%w[io.output.buffer rails.response.write writes-global.headers]])
      expect(labels_of(effects, controller, "send_file"))
        .to eq([%w[io.files.read io.output.buffer rails.response.write writes-global.headers]])
    end

    it "labels render_to_string with the meaning alone, since it answers nothing" do
      expect(labels_of(effects, controller, "render_to_string")).to eq([%w[rails.response.write]])
      expect(labels_of(effects, controller, "render_to_body")).to eq([%w[rails.response.write]])
    end

    it "places the session and the flash in the session cell, and cookies in the headers" do
      expect(labels_of(effects, "self.session", "[]")).to eq([%w[rails.session.read reads-global.session]])
      expect(labels_of(effects, "self.session", "[]=")).to eq([%w[rails.session.write writes-global.session]])
      expect(labels_of(effects, "self.flash", "[]=")).to eq([%w[rails.flash.write writes-global.session]])
      expect(labels_of(effects, "self.cookies", "[]=")).to eq([%w[rails.cookie.write writes-global.headers]])
    end

    it "gives no row writes-this" do
      expect(effects.attributions.flat_map { |a| a.labels.map(&:to_s) }).not_to include("writes-this")
    end
  end

  describe "rigor-rails-i18n" do
    let(:effects) { Rigor::Plugin::RailsI18n::Effects }

    it "reads and writes the locale cell" do
      expect(labels_of(effects, "I18n", "t")).to eq([%w[rails.i18n.translate reads-global.locale]])
      %w[locale default_locale].each do |selector|
        expect(labels_of(effects, "I18n", selector)).to eq([%w[reads-global.locale]])
      end
      %w[locale= default_locale= with_locale].each do |selector|
        expect(labels_of(effects, "I18n", selector)).to eq([%w[writes-global.locale]])
      end
    end

    it "keeps a backend swap a bare writes-global" do
      expect(labels_of(effects, "I18n", "backend=")).to eq([%w[writes-global]])
    end
  end

  describe "rigor-activesupport-core-ext" do
    let(:effects) { Rigor::Plugin::ActivesupportCoreExt::Effects }

    it "reads and writes the timezone cell" do
      expect(labels_of(effects, "Time", "zone")).to eq([%w[reads-global.timezone]])
      %w[zone= use_zone zone_default=].each do |selector|
        expect(labels_of(effects, "Time", selector)).to eq([%w[writes-global.timezone]])
      end
    end
  end

  describe "the core catalogue" do
    let(:catalog) { Rigor::Effects::Catalog.default }

    def core(owner, selector, singleton: false)
      catalog.lookup(owner, selector, singleton: singleton).labels.to_a.sort
    end

    it "places the process environment in the env cell" do
      expect(core("ENV", "fetch")).to eq(%w[reads-global.env])
      expect(core("ENV", "store")).to eq(%w[writes-global.env])
      expect(core("Dir", "home", singleton: true)).to eq(%w[reads-global.env])
      expect(core("Dir", "tmpdir", singleton: true)).to eq(%w[reads-global.env])
      %w[localtime getlocal].each { |selector| expect(core("Time", selector)).to eq(%w[reads-global.env]) }
      %w[local mktime parse].each do |selector|
        expect(core("Time", selector, singleton: true)).to eq(%w[reads-global.env])
      end
    end

    it "places the working directory in the cwd cell" do
      expect(core("Dir", "getwd", singleton: true)).to eq(%w[reads-global.cwd])
      expect(core("FileUtils", "pwd", singleton: true)).to eq(%w[reads-global.cwd])
      expect(core("FileUtils", "cd", singleton: true)).to eq(%w[writes-global.cwd])
      expect(core("FileUtils", "chdir", singleton: true)).to eq(%w[writes-global.cwd])
      expect(core("Pathname", "pwd", singleton: true)).to eq(%w[reads-global.cwd])
      expect(core("Process", "daemon", singleton: true)).to eq(%w[io.process writes-global.cwd])
      expect(core("File", "absolute_path", singleton: true)).to eq(%w[reads-global.cwd])
      expect(core("File", "expand_path", singleton: true)).to eq(%w[reads-global.cwd reads-global.env])
      expect(core("Pathname", "expand_path")).to eq(%w[reads-global.cwd reads-global.env])
      %w[realpath realdirpath].each do |selector|
        expect(core("File", selector, singleton: true)).to eq(%w[io.files.read reads-global.cwd])
        expect(core("Pathname", selector)).to eq(%w[io.files.read reads-global.cwd])
      end
    end

    it "places the encoding defaults in the encoding cell" do
      expect(core("Encoding", "default_external", singleton: true)).to eq(%w[reads-global.encoding])
      expect(core("Encoding", "default_internal", singleton: true)).to eq(%w[reads-global.encoding])
      expect(core("Encoding", "default_internal=", singleton: true)).to eq(%w[writes-global.encoding])
    end
  end
end
