# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "rigor/language_server"
require "rigor/configuration"
require "rigor/reflection/definition_sites"

WORLD_REVALIDATION_AR_LIB = File.expand_path("../../../plugins/rigor-activerecord/lib", __dir__)
$LOAD_PATH.unshift(WORLD_REVALIDATION_AR_LIB) unless $LOAD_PATH.include?(WORLD_REVALIDATION_AR_LIB)
require "rigor-activerecord"

# Issue #3634 (ADR-134; falsifier F-4 of #3567) — an edit on disk reaches a position request with no notification
# from the client: no `workspace/didChangeWatchedFiles`, no save round. After each edit the warm server answers what
# a server started after the edit answers, on three reads:
#
# - the hover answer, through the position-index cache (the index was served from the cache before the edit);
# - the direct answer: a scope seeded by `ProjectContext#fold_view_for` and typed with no cache, the route a lister
#   takes for a file that is not an open document;
# - for an edit that moves a definer, `Reflection.method_definers`' targets through the same fold view.
#
# Every edit changes its file's size, so no example depends on a timestamp's resolution.
RSpec.describe "LSP world revalidation with no client notification" do
  let(:dir) { File.realpath(Dir.mktmpdir("rigor-lsp-world-")) }
  let(:main_path) { File.join(dir, "lib", "main.rb") }
  let(:main_source) do
    <<~RUBY
      class Main
        def run
          made = Sibling.new.make
          kid = Child.new
          greeted = kid.greet
          built = Factory.new.build
          extra = Factory.new.extra
          user = User.find(1)
          nick = user.nickname
          [made, greeted, built, extra, nick]
        end
      end
    RUBY
  end

  around do |example|
    Dir.chdir(dir) { example.run }
  ensure
    FileUtils.rm_rf(dir)
  end

  before do
    write("lib/alpha.rb", "class Alpha\n  def greet = \"a\"\nend\n\nclass Beta\n  def greet = :b\nend\n")
    # `more` is a configured path no plugin lists, so only the listing of the configured paths sees a file added
    # there: rigor-activerecord lists `lib` and `app/models` itself.
    write("more/sibling.rb", "class Sibling\n  def make = Alpha.new\nend\n")
    write("more/child.rb", "class Child < Alpha\nend\n")
    write("lib/factory.rb", "class Factory\nend\n")
    write("sig/factory.rbs", "class Factory\n  def build: () -> Alpha\nend\n")
    write("app/models/application_record.rb", "class ApplicationRecord\nend\n")
    write("app/models/user.rb", "class User < ApplicationRecord\nend\n")
    write("db/schema.rb", schema("string"))
    write("lib/main.rb", main_source)
  end

  def write(rel, text)
    path = File.join(dir, rel)
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, text)
  end

  def schema(type)
    <<~SCHEMA
      ActiveRecord::Schema[8.0].define(version: 2026_05_07_000000) do
        create_table "users", force: :cascade do |t|
          t.#{type} "nickname", null: false
        end
      end
    SCHEMA
  end

  def uri_of(rel) = "file://#{File.join(dir, rel)}"

  def configuration
    Rigor::Configuration.new("paths" => %w[lib app more], "signature_paths" => ["sig"],
                             "plugins" => ["rigor-activerecord"])
  end

  def build_server
    table = Rigor::LanguageServer::BufferTable.new
    context = Rigor::LanguageServer::ProjectContext.new(configuration: configuration)
    hover = Rigor::LanguageServer::HoverProvider.new(buffer_table: table, project_context: context)
    server = Rigor::LanguageServer::Server.new(buffer_table: table, project_context: context, log: ->(_) {},
                                               hover_provider: hover)
    server.dispatch("initialize", { capabilities: {} })
    server.dispatch("initialized", {})
    server.dispatch("textDocument/didOpen",
                    { textDocument: { uri: uri_of("lib/main.rb"), languageId: "ruby", version: 1,
                                      text: main_source } })
    server
  end

  def position_of(needle)
    line = main_source.lines.index { |text| text.include?(needle) }
    { line: line, character: main_source.lines[line].index(needle) + 1 }
  end

  def hover_type(server, local)
    answer = server.dispatch("textDocument/hover",
                             { textDocument: { uri: uri_of("lib/main.rb") }, position: position_of("#{local} =") })
    answer && answer[:contents][:value][/^(?:type: +|# (?:Type|Return)\n)(.*)$/, 1]
  end

  # The type of the local's write, typed from a freshly seeded scope with no position-index cache.
  def direct_type(context, local)
    Rigor::LanguageServer::RequestScope.run(context.configuration) do
      scope = context.seeded_scope_for(path: main_path, bytes: main_source)
      root = Prism.parse(main_source, filepath: main_path).value
      index = Rigor::Inference::ScopeIndexer.index(root, default_scope: scope)
      node = find_write(root, local)
      index[node].type_of(node.value).describe
    end
  end

  def find_write(node, name)
    return node if node.is_a?(Prism::LocalVariableWriteNode) && node.name == name

    node.compact_child_nodes.each do |child|
      found = find_write(child, name)
      return found if found
    end
    nil
  end

  def definers(context)
    Rigor::LanguageServer::RequestScope.run(context.configuration) do
      view = context.fold_view_for(path: main_path, bytes: main_source)
      sites = Rigor::Reflection::DefinitionSites.for_fold(view.fold)
      found = Rigor::Reflection.method_definers("Child", :greet, kind: :instance, scope: view.scope, sites: sites)
      "#{found.targets.join(',')} closed=#{found.closed?}"
    end
  end

  # Every answer is a String, so a failure prints answers and never a scope, an index or a token.
  def read(server, local, first)
    context = server.project_context
    row = {}
    %i[hover direct definers].rotate(%i[hover direct definers].index(first)).each do |route|
      row[route] = case route
                   when :hover then hover_type(server, local)
                   when :direct then direct_type(context, local)
                   else definers(context)
                   end
    end
    row
  end

  # A server whose index for `lib/main.rb` is one the position-index cache serves, and its token.
  def warm_server(local)
    server = build_server
    2.times { read(server, local, :hover) }
    [server, server.project_context.world_token]
  end

  edits = {
    "an edit to a sibling's method body" => [:made, ->(spec) { spec.write("more/sibling.rb", <<~RUBY) }],
      class Sibling
        def make = Beta.new
      end
    RUBY
    "a method added to a sibling" => [:greeted, ->(spec) { spec.write("more/child.rb", <<~RUBY) }],
      class Child < Alpha
        def greet = 1
      end
    RUBY
    "a method added in a new file under a configured path" =>
      [:greeted, ->(spec) { spec.write("more/child_more.rb", "class Child\n  def greet = 1\nend\n") }],
    "a file removed from a configured path" =>
      [:made, ->(spec) { File.delete(File.join(spec.dir, "more/sibling.rb")) }],
    "an edit to a sig/ file" =>
      [:built, ->(spec) { spec.write("sig/factory.rbs", "class Factory\n  def build: () -> Beta\nend\n") }],
    "a new sig/ file" =>
      [:extra, ->(spec) { spec.write("sig/factory_extra.rbs", "class Factory\n  def extra: () -> Beta\nend\n") }],
    "an edit to db/schema.rb, which a plugin read" =>
      [:nick, ->(spec) { spec.write("db/schema.rb", spec.schema("integer")) }]
  }

  edits.each do |label, (local, apply)|
    # The route asked first after the edit is the one that has to notice it: the token read of a cached hover, or
    # the fold view of an uncached typing.
    %i[hover direct].each do |first|
      it "answers as a server started after #{label} does, asked by #{first} first" do
        server, before = warm_server(local)
        baseline = read(server, local, :hover)

        apply.call(self)
        warm = read(server, local, first)

        expect(warm).to eq(read(build_server, local, :hover))
        expect(warm).not_to eq(baseline)
        expect(server.project_context.world_token == before).to be(false)
      end
    end
  end

  def counted(receiver, name)
    calls = 0
    allow(receiver).to receive(name).and_wrap_original do |original, *args, **kwargs, &block|
      calls += 1
      original.call(*args, **kwargs, &block)
    end
    -> { calls }
  end

  it "keeps the world, and serves the index, when nothing on disk moved" do
    server, before = warm_server(:nick)
    context = server.project_context
    environment = context.environment
    builds = counted(Rigor::Inference::ScopeIndexer, :index)

    hover_type(server, :nick)

    expect(builds.call).to eq(0)
    expect(context.environment.equal?(environment)).to be(true)
    expect(context.world_token == before).to be(true)
  end

  # A moved stat tuple over the same bytes is not a moved input: the digest is the authority (ADR-87).
  it "keeps the world when a signature file and a plugin's input are touched and not changed" do
    server, before = warm_server(:nick)
    context = server.project_context
    environment = context.environment
    later = Time.now + 10

    %w[sig/factory.rbs db/schema.rb].each { |rel| File.utime(later, later, File.join(dir, rel)) }
    hover_type(server, :nick)

    expect(context.environment.equal?(environment)).to be(true)
    expect(context.world_token == before).to be(true)
  end

  # The listings and the stats are a request's, not a read's: a request that reads the token and then builds an
  # index asks once.
  it "revalidates once per request" do
    server, = warm_server(:nick)
    asked = counted(Rigor::Analysis::Runner::DependencyRows, :plugin_boundary_rows)

    hover_type(server, :nick)
    expect(asked.call).to eq(1)

    write("more/sibling.rb", "class Sibling\n  def make = Beta.new\nend\n")
    builds = counted(Rigor::Inference::ScopeIndexer, :index)
    hover_type(server, :nick)

    expect(builds.call).to eq(1)
    expect(asked.call).to eq(2)
  end

  # A reset drops the whole world, so the request that notices an edit pays one rebuild and the next one none.
  it "rebuilds once for an edit, and serves the request after it from the cache" do
    server, = warm_server(:nick)
    write("db/schema.rb", schema("integer"))
    hover_type(server, :nick)
    context = server.project_context
    environment = context.environment
    builds = counted(Rigor::Inference::ScopeIndexer, :index)

    expect(hover_type(server, :nick)).to eq("Integer")
    expect(builds.call).to eq(0)
    expect(context.environment.equal?(environment)).to be(true)
  end
end
