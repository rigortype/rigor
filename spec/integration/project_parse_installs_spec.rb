# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "timeout"
require "tmpdir"

# Issue #4123 — a `Rigor::Source::ProjectParse` parse made with no target installed reads Prism's default version, and
# nothing reports it. This runs the commands and the language server as their own processes, with every bundled plugin
# over the plugins' own demo projects, and `spec/fixtures/preload/project_parse_guard.rb` logging each such parse.
RSpec.describe "every project parse runs under an installed target" do
  let(:root) { File.expand_path("../..", __dir__) }
  let(:log) { File.join(Dir.pwd, "parses.log") }
  let(:environment) { { "RIGOR_PROJECT_PARSE_LOG" => log } }
  let(:rigor) do
    [Gem.ruby, "-I#{root}/lib", "-r#{root}/spec/fixtures/preload/project_parse_guard.rb", "#{root}/exe/rigor"]
  end
  let(:plugins) { Dir.children("#{root}/plugins").grep(/\Arigor-/).sort - ["rigor-rails"] }
  # Valid up to Ruby 3.3 only, so the file is dropped by any parse for another version.
  let(:old_syntax) { "def fill(list, &blk) = list[0, &blk] = 1" }

  around { |example| Dir.mktmpdir("rigor-parse-installs-") { |dir| Dir.chdir(dir) { example.run } } }

  def write(files)
    files.each do |name, source|
      FileUtils.mkdir_p(File.dirname(name))
      File.write(name, source)
    end
  end

  # The bundled plugins' demo sources in one project.
  def merged_demos
    Dir.glob("#{root}/plugins/*/demo/{app,config,db,lib,spec}").each do |tree|
      FileUtils.cp_r(tree, ".")
    end
    Dir.glob("#{root}/plugins/rigor-{dry-*,ffi,graphql,sorbet}/demo/demo.rb") do |demo|
      write("lib/#{demo[%r{plugins/rigor-([^/]+)}, 1].tr('-', '_')}_demo.rb" => File.read(demo))
    end
    write("lib/inline.rb" => "# rbs_inline: enabled\nrequire_relative \"runtime\"\nclass Inline\n  " \
                             "#: (Integer) -> String\n  def show(count) = count.to_s\nend\n",
          "app/controllers/fill_controller.rb" => "class FillController\n  #{old_syntax}\nend\n",
          "app/probes/one.probe" => "1\n")
    settings([*plugins.map { |gem| gem == "rigor-actionpack" ? checked_views : gem }, probe])
  end

  # Parses with no version while the project scan compiles template units; see the fixture.
  def probe = "#{root}/spec/fixtures/preload/project_parse_probe_plugin.rb"

  def checked_views = { "gem" => "rigor-actionpack", "config" => { "view_type_checks" => true } }

  def settings(plugins)
    write(".rigor.yml" => JSON.generate("target_ruby" => "3.3", "paths" => %w[app lib spec], "plugins" => plugins,
                                        "cache" => { "path" => ".cache" }))
  end

  def parses = File.exist?(log) ? File.readlines(log, chomp: true).map { |line| line.split("\t") } : []

  def not_a_crash = satisfy("print no backtrace") { |output| !output.match?(/\.rb:\d+:in '/) }

  # Both halves: nothing parsed without a target, and `at_least` source files of Rigor parsed with this one.
  def expect_installed(at_least:)
    expect(missing).to eq([])
    readers = parses.filter_map { |caller, target| caller if target == "3.3" }.uniq
    expect(readers.size).to be >= at_least, readers.join("\n")
  end

  def missing = parses.select { |_caller, target| target == "MISSING" }.map { |row| row.drop(2).first(12) }.uniq

  # One `rigor lsp` session. The block gets a `deliver` for a message and a `diagnostics` that waits until every given
  # path is published, which a debouncer thread does, and answers `[code, message]` rows by path.
  def language_server
    Open3.popen3(environment, *rigor, "lsp") do |input, output, errors, thread|
      drain = Thread.new { errors.read }
      deliver = lambda do |method, params = {}, id: nil|
        body = JSON.generate({ jsonrpc: "2.0", id: id, method: method, params: params }.compact)
        input.write("Content-Length: #{body.bytesize}\r\n\r\n#{body}")
        frame(output) { |message| message["id"] == id && !message.key?("method") } if id
      end
      diagnostics = ->(*paths) { published(output, paths) }
      deliver.call("initialize", { capabilities: {} }, id: 1)
      yield deliver, diagnostics
      deliver.call("shutdown", id: 99)
      deliver.call("exit")
      Timeout.timeout(60) { thread.join }
      drain.value
    end
  end

  # The next frame the block accepts.
  def frame(output)
    Timeout.timeout(120) do
      loop do
        length = output.gets("\r\n\r\n")[/Content-Length: (\d+)/, 1].to_i
        message = JSON.parse(output.read(length))
        return message if yield message
      end
    end
  end

  def published(output, paths)
    waiting = paths.to_h { |path| [uri(path), path] }
    rows = {}
    frame(output) do |message|
      path = message["method"] == "textDocument/publishDiagnostics" && waiting.delete(message.dig("params", "uri"))
      rows[path] = message.dig("params", "diagnostics").map { it.values_at("code", "message") } if path
      waiting.empty?
    end
    rows
  end

  def uri(path) = "file://#{File.realpath(path)}"

  def open_document(path, text = File.read(path))
    { textDocument: { uri: uri(path), languageId: "ruby", version: 1, text: text } }
  end

  def change_document(path, version)
    { textDocument: { uri: uri(path), version: version }, contentChanges: [{ text: "#{File.read(path)}\n" }] }
  end

  it "holds in the commands" do
    merged_demos
    one = "app/controllers/users_controller.rb"
    [%w[check --no-cache], %w[check --workers=2 --no-cache], %w[check --incremental],
     %w[check --verify-incremental --verify-incremental-edits=1], %w[unused], %w[effects update], %w[effects diff],
     %w[sig-gen --print app], %w[type-scan app], %w[coverage --protection app],
     ["coverage", "--protection", "--mutation", "--limit=2", one], ["lens", one], ["annotate", one], ["trace", one],
     ["type-of", "#{one}:15:7"], %w[triage], %w[plugins], %w[doctor]].each do |args|
      output, status = Open3.capture2e(environment, *rigor, *args, stdin_data: "")
      # 1 is a run with findings. A crash is 1 too, with a backtrace.
      expect([status.exitstatus, output]).to match([be <= 1, not_a_crash]), "#{args.join(' ')}\n#{output}"
    end
    expect_installed(at_least: 25)
  end

  it "holds in the language server" do
    merged_demos
    paths = %w[app/controllers/users_controller.rb app/models/user.rb]
    language_server do |deliver, diagnostics|
      paths.each { deliver.call("textDocument/didOpen", open_document(it)) }
      diagnostics.call(*paths)
      paths.each { deliver.call("textDocument/didChange", change_document(it, 2)) }
      diagnostics.call(*paths)
      deliver.call("textDocument/didSave", { textDocument: { uri: uri(paths.first) } })
      diagnostics.call(paths.first)
      at = { textDocument: { uri: uri(paths.first) }, position: { line: 21, character: 18 } }
      %w[hover completion signatureHelp definition references].each.with_index(2) do |name, id|
        deliver.call("textDocument/#{name}", at, id: id)
      end
    end
    expect_installed(at_least: 20)
  end

  # The controller whose syntax only the target accepts is the one that passes the partial an `Admin`.
  it "publishes what the command reports on a partial, whose locals another file passes" do
    home = "class HomeController < ApplicationController\n  def show\n    " \
           "render partial: \"shared/card\", locals: { user: User.new, admin: false }\n  end\nend\n"
    admin = home.sub("HomeController", "AdminController").sub("User.new, admin: false", "Admin.new, admin: true")
    write("app/models/user.rb" => "class User\n  def name = \"n\"\nend\n",
          "app/models/admin.rb" => "class Admin\n  def name = \"n\"\n  def level = 1\nend\n",
          "sig/models.rbs" => "class User\n  def name: () -> String\nend\n" \
                              "class Admin\n  def name: () -> String\n  def level: () -> Integer\nend\n",
          "app/controllers/home_controller.rb" => home,
          "app/controllers/admin_controller.rb" => admin.sub("\n", "\n  #{old_syntax}\n"),
          "app/views/shared/_card.html.erb" => "<% if admin %><%= user.level %><% end %>\n<%= 1.missing %>\n")
    settings([checked_views])
    card = "app/views/shared/_card.html.erb"
    published = nil
    language_server do |deliver, diagnostics|
      deliver.call("textDocument/didOpen", open_document(card))
      published = diagnostics.call(card).fetch(card)
    end
    expect(published).to match([["call.undefined-method", a_string_including("missing")]])
    expect_installed(at_least: 3)
  end
end
