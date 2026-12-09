# frozen_string_literal: true

require_relative "../../support/references_ledger_project"

# Issue #3567 (ADR-136 R3: WD2, WD3) — tier 2 of the name ledger: the family of the definer under the cursor, and the
# typed verdict of every row tiers 0 and 1 left open. One example per verdict and per `site.*` reason.
RSpec.describe Rigor::References::Ledger do
  let(:item) { "class Item\n  def label = \"item\"\n  def label=(value); end\nend\n" }
  let(:projects) { [] }

  def project(files = {}, **)
    projects << ReferencesLedgerProject.new({ "item.rb" => item }.merge(files), **)
  end

  def current = projects.last

  after { projects.each(&:remove) }

  # The rows of `label` for `Item#label` on `rel`'s 1-based `line`, as `[shape, verdict, reason]`.
  def rows_at(rel, line, name: "label", target: "Item#label")
    current.rows(name, target).fetch("#{rel}:#{line}")
  end

  def call_at(rel, line, **) = rows_at(rel, line, **).find { |shape, *| shape != :def }

  describe "the verdicts" do
    it "is bound for a call whose every lookup lands in the family, with the definer as its target" do
      project("main.rb" => "Item.new.label\n")

      ledger = current.ledger("label", "Item#label")
      row = ledger.rows.find { |candidate| candidate.path == "main.rb" }
      expect([row.verdict, row.targets.map(&:to_s), row.reason]).to eq([:bound, ["Item#label"], nil])
    end

    it "is bound through safe navigation, which skips nil" do
      project("main.rb" => "def show(c) = (c ? Item.new : nil)&.label\n")

      expect(call_at("main.rb", 1)).to eq([:call, :bound, nil])
    end

    it "is foreign for a call that lands on an unrelated class's definer" do
      project("main.rb" => "class Other\n  def label = 1\nend\nOther.new.label\n")

      expect(call_at("main.rb", 4)).to eq([:call, :foreign, nil])
      expect(rows_at("main.rb", 2)).to eq([[:def, :foreign, nil]])
    end

    it "is foreign for a call that lands on a library's method, on a core receiver and through a superclass" do
      project("main.rb" => "class Shelf\n  def size = 1\nend\nclass Bag < Array; end\n[1].size\nBag.new.size\n")

      expect([5, 6].map { |line| call_at("main.rb", line, name: "size", target: "Shelf#size") })
        .to all(eq([:call, :foreign, nil]))
    end

    it "is foreign for a def of a module whose includer set is closed and holds nothing in H" do
      project("main.rb" => "module Unrelated\n  def label = 1\nend\nclass Box\n  include Unrelated\nend\n")

      expect(rows_at("main.rb", 2)).to eq([[:def, :foreign, nil]])
    end

    it "keeps tier 1's inert and other-name rows" do
      project("main.rb" => "# the label of an item\n@label = Item.new.label?\n")

      expect([rows_at("main.rb", 1), rows_at("main.rb", 2)])
        .to eq([[[:comment, :inert, nil]], [%i[ivar other_name] + [nil], %i[call other_name] + [nil]]])
    end

    it "is unresolved, with a reason, for anything else" do
      project("main.rb" => "def show(x) = x.label\n")

      expect(call_at("main.rb", 1)).to eq([:call, :unresolved, "site.untyped-receiver"])
    end
  end

  describe "the family (WD2)" do
    it "takes overriders below the definer and definers above it, and no sibling a shared ancestor holds" do
      project("main.rb" => <<~RUBY)
        class Base; def label = "base"; end
        class Shown < Base; def label = "shown"; end
        class Sub < Shown; def label = "sub"; end
        class Sibling < Base; end
        class Apart < Item; end
        class Record; def title = 1; end
        class Post < Record; def label = "post"; end
      RUBY

      members = current.ledger("label", "Shown#label").family.definers
      expect(members).to contain_exactly(["Base", :instance], ["Shown", :instance], ["Sub", :instance])
    end

    it "holds both sides of a `module_function` method, whose self calls also run with the module as self" do
      project("main.rb" => <<~RUBY)
        module Shell
          def label = 1
          def show = label
          module_function :label, :show
        end
        Shell.label
      RUBY

      members = current.ledger("label", "Shell#label").family.definers
      expect(members).to contain_exactly(["Shell", :instance], ["Shell", :singleton])
      expect([3, 6].map { |line| call_at("main.rb", line, target: "Shell#label") }).to all(eq([:call, :bound, nil]))
    end
  end

  describe "the site.* reasons" do
    it "names site.untyped-receiver for a Dynamic receiver, and counts it" do
      project("main.rb" => "def show(x) = x.label\ndef again(y) = y&.label\n")

      ledger = current.ledger("label", "Item#label")
      expect(ledger.untyped_receivers).to eq(2)
      expect(ledger.bound_rows.map(&:path)).to eq(["item.rb"])
    end

    it "names site.unknown-self for a self call at the top level, in an opaque block, and a chain from one" do
      project("main.rb" => <<~'RUBY')
        label
        class Item
          def show = configure { label }
          def chain = configure { itself.label }
          def quoted = "#{run { label }}"
          def kept = configure { @item.label }
        end
      RUBY

      # Line 5's block is one the evaluator never enters: the index walk marks its `self` unknown.
      expect([1, 3, 4, 5, 6].map { |line| call_at("main.rb", line) })
        .to all(eq([:call, :unresolved, "site.unknown-self"]))
    end

    it "names site.lower-bound-receiver for a receiver a descendant's override or ivar write may change" do
      project("main.rb" => <<~RUBY)
        class Other
          def label = "other"
        end
        class Factory
          def make = Item.new
          def self.build = Item.new
          def show = make.label
          def show_self = self.make.label
          def self.show = build.label
          def initialize = @item = Item.new
          def held = @item.label
        end
        class SubFactory < Factory
          def make = Other.new
          def self.build = Other.new
          def initialize = @item = Other.new
        end
      RUBY

      expect([7, 8, 9, 11].map { |line| call_at("main.rb", line) })
        .to all(eq([:call, :unresolved, "site.lower-bound-receiver"]))
    end

    it "names site.lower-bound-receiver for a self call's receiver in a module an includer's override may change" do
      project("main.rb" => <<~RUBY)
        module Maker
          def make = Item.new
          def show = make.label
        end
        class Shop
          include Maker
          def make = 1
        end
      RUBY

      expect(call_at("main.rb", 3)).to eq([:call, :unresolved, "site.lower-bound-receiver"])
    end

    # The review's coarse rule: a value from `self` is a lower bound wherever any project descendant, includer or
    # extender of `self`'s class defines a method or writes an ivar, whatever it defines.
    describe "a receiver whose value may come from self (the coarse rule)" do
      let(:factory) do
        <<~RUBY
          class Box
            def initialize(value) = @value = value
            def value = @value
          end
          class Factory
            def make = Item.new
            def wrap(x) = x
            def initialize = @item = Item.new
            def x1 = (x = make; x.label)
            def x2 = (make).label
            def x4 = @item.label
            def x8 = wrap(make).label
            def x9 = [make].first.label
            def x10 = method(:make).call.label
            def x11 = Box.new(make).value.label
            def x12 = send(:make).label
            def x12b = public_send(:make).label
            def x13 = self.make.label
            def plain = make.label
          end
        RUBY
      end

      # x10 and x11 type as untyped today, which the verdict reads first; every shape stays unresolved.
      it "names site.lower-bound-receiver for each where a subclass defines any method" do
        project("main.rb" => "#{factory}class SubFactory < Factory\n  def unrelated = 1\nend\n")

        expect([*9..13, *16..19].map { |line| call_at("main.rb", line) })
          .to all(eq([:call, :unresolved, "site.lower-bound-receiver"]))
        expect([14, 15].map { |line| call_at("main.rb", line) })
          .to all(eq([:call, :unresolved, "site.untyped-receiver"]))
      end

      # The post-review cut: a descendant that exists is open, whatever it defines.
      it "names site.lower-bound-receiver for each where an empty subclass exists" do
        project("main.rb" => "#{factory}class SubFactory < Factory\nend\n")

        expect([*9..13, *16..19].map { |line| call_at("main.rb", line) })
          .to all(eq([:call, :unresolved, "site.lower-bound-receiver"]))
      end

      it "names site.lower-bound-receiver for self through a local or a block (x16, x17)" do
        project("main.rb" => <<~RUBY)
          class Factory
            def item = Item.new
            def x16 = (me = self; me.item.label)
            def x17 = [self].map { |s| s.item }.first.label
          end
          class SubFactory < Factory
            def unrelated = 1
          end
        RUBY

        expect([3, 4].map { |line| call_at("main.rb", line) })
          .to all(eq([:call, :unresolved, "site.lower-bound-receiver"]))
      end

      it "keeps self through a local bound for a class with no subclass (ok1)" do
        project("main.rb" => "class Factory\n  def make = Item.new\n  def show = (me = self; me.make.label)\nend\n")

        expect(call_at("main.rb", 3)).to eq([:call, :bound, nil])
      end

      {
        "an included hook that class_evals a def into the base (x19)" =>
          "module Hook\n  def self.included(base) = base.class_eval { def make = 1 }\nend\n" \
          "class SubFactory < Factory\n  include Hook\nend\n",
        "a computed define_method in the subclass (x22)" =>
          "class SubFactory < Factory\n  NAME = :make\n  define_method(NAME) { 1 }\nend\n",
        "a class a constant write creates from Factory (x23)" =>
          "SubFactory = Class.new(Factory) do\n  def make = 1\nend\n"
      }.each do |shape, sub|
        it "names site.lower-bound-receiver for make.label past #{shape}" do
          project("main.rb" => "class Factory\n  def make = Item.new\n  def show = make.label\nend\n#{sub}")

          expect(call_at("main.rb", 3)).to eq([:call, :unresolved, "site.lower-bound-receiver"])
        end
      end

      it "names site.lower-bound-receiver where a subclass only writes an ivar, or sets one by name" do
        fac = "class Factory\n  def make = Item.new\n  def show = make.label\nend\n"
        project("main.rb" => "#{fac}class Sub < Factory\n  @count = 0\nend\n",
                "other.rb" => "#{fac.gsub('Factory', 'Shop')}class Till < Shop\n  instance_variable_set(:@x, 1)\nend\n")

        expect([call_at("main.rb", 3), call_at("other.rb", 3)])
          .to all(eq([:call, :unresolved, "site.lower-bound-receiver"]))
      end

      it "names site.lower-bound-receiver for a value from self in a module whose includer set is open" do
        project("main.rb" => "module Helper\n  def make = Item.new\n  def show = make.label\nend\n" \
                             "Object.new.extend(Helper)\n")

        expect(call_at("main.rb", 3)).to eq([:call, :unresolved, "site.lower-bound-receiver"])
      end

      it "keeps make.label bound for a class with no descendant (the control)" do
        project("main.rb" => factory)

        expect(call_at("main.rb", 19)).to eq([:call, :bound, nil])
      end
    end

    it "names site.lower-bound-receiver where a module a subclass mixes in overrides the call or writes the ivar" do
      project("main.rb" => <<~RUBY)
        class Factory
          def make = Item.new
          def show = make.label
          def initialize = @item = Item.new
          def held = @item.label
        end
        module Other
          def make = 1
          def reset = @item = 1
        end
        class SubFactory < Factory
          include Other
        end
      RUBY

      expect([3, 5].map { |line| call_at("main.rb", line) })
        .to all(eq([:call, :unresolved, "site.lower-bound-receiver"]))
    end

    it "names site.lower-bound-receiver where a subclass mixes in a library module RBS does not know" do
      project("main.rb" => <<~RUBY)
        class Factory
          def make = Item.new
          def show = make.label
          def initialize = @item = Item.new
          def held = @item.label
        end
        class SubFactory < Factory
          include Some::Gem
        end
      RUBY

      expect([3, 5].map { |line| call_at("main.rb", line) })
        .to all(eq([:call, :unresolved, "site.lower-bound-receiver"]))
    end

    it "names site.lower-bound-receiver where a subclass mixes in a library module RBS shows declaring the name" do
      project("main.rb" => <<~RUBY)
        class Factory
          def clamp = Item.new
          def show = clamp.label
        end
        class SubFactory < Factory
          include Comparable
        end
      RUBY

      expect(call_at("main.rb", 3)).to eq([:call, :unresolved, "site.lower-bound-receiver"])
    end

    it "names site.lower-bound-receiver past a subclass that only includes a library module, and past an extender" do
      project("main.rb" => <<~RUBY)
        class Factory
          def make = Item.new
          def show = make.label
        end
        class SubFactory < Factory
          include Comparable
        end
        module Maker
          def make = Item.new
          def show = make.label
        end
        class Shop
          extend Maker
        end
      RUBY

      expect([3, 10].map { |line| call_at("main.rb", line) })
        .to all(eq([:call, :unresolved, "site.lower-bound-receiver"]))
    end

    it "names site.lower-bound-receiver for a self call's receiver in a module an extender overrides" do
      project("main.rb" => <<~RUBY)
        module Maker
          def make = Item.new
          def show = make.label
        end
        class Shop
          extend Maker
          def self.make = 1
        end
      RUBY

      expect(call_at("main.rb", 3)).to eq([:call, :unresolved, "site.lower-bound-receiver"])
    end

    describe "a receiver whose value an overridden call may produce (x1–x6)" do
      let(:factory) do
        <<~RUBY
          class Factory
            def make = Item.new
            def ready = true
            def initialize = @item = build
            def build = Item.new
            def x1 = (x = make; x.label)
            def x2 = (make).label
            def x3 = begin; make; end.label
            def x4 = @item.label
            def x5 = (make rescue make).label
            def x6 = (ready ? make : make).label
            def x7 = (ready && make || make).label
            def plain = (x = Item.new; x.label)
            def each_one = [Item.new].each { |i| i.label }
            def typed = (f = Factory.new; f.make.label)
            def multi; _, x = 1, make; x.label; end
            def chained = (x = (y = make); x.label)
            def matched; case make; in x then x.label; end; end
            def yielded = [make].each { |i| i.label }
            def bound_by = (make => x; x.label)
            def factory_for = Factory.new
            def setup = @held = factory_for.make
            def by_name = @held.label
          end
        RUBY
      end

      it "names site.lower-bound-receiver through a local, parentheses, begin, an ivar, a rescue, a branch and ||" do
        project("main.rb" => "#{factory}class SubFactory < Factory\n  def make = 1\n  def build = 1\nend\n")

        expect([*6..12, *16..20, 23].map { |line| call_at("main.rb", line) })
          .to all(eq([:call, :unresolved, "site.lower-bound-receiver"]))
        expect([13, 14].map { |line| call_at("main.rb", line) }).to all(eq([:call, :bound, nil]))
      end

      it "keeps each bound where no descendant overrides the call" do
        project("main.rb" => factory)

        expect((6..20).map { |line| call_at("main.rb", line) }).to all(eq([:call, :bound, nil]))
      end
    end

    describe "an ivar code elsewhere in the corpus may write (iv1, iv2)" do
      let(:till) { "class Till\n  def initialize = @item = Item.new\n  def show = @item.label\nend\n" }

      {
        "instance_variable_set (iv1)" => "Till.new.instance_variable_set(:@item, Object.new)\n",
        "an instance_eval block (iv2)" => "Till.new.instance_eval { @item = Object.new }\n",
        "an instance_exec block" => "Till.new.instance_exec { @item = Object.new }\n",
        "an instance_variable_set of a computed name" => "def poke(name) = Till.new.instance_variable_set(name, 1)\n"
      }.each do |shape, source|
        it "names site.lower-bound-receiver for an ivar #{shape} may write, from a file outside paths:" do
          project({ "main.rb" => till, "spec/till_spec.rb" => source }, fold: %w[item.rb main.rb])

          expect(call_at("main.rb", 3)).to eq([:call, :unresolved, "site.lower-bound-receiver"])
        end
      end

      it "keeps an ivar bound that no code elsewhere writes by name" do
        project("main.rb" => till, "spec/till_spec.rb" => "Till.new.instance_variable_set(:@other, 1)\n")

        expect(call_at("main.rb", 3)).to eq([:call, :bound, nil])
      end
    end

    it "names site.lower-bound-receiver for a typed global" do
      project("main.rb" => "$item = Item.new\ndef global_label = $item.label\n")

      expect(call_at("main.rb", 2)).to eq([:call, :unresolved, "site.lower-bound-receiver"])
    end

    it "keeps an ivar bound whose write is a constant's call, though the project defines that name elsewhere" do
      project("main.rb" => <<~RUBY)
        class Registry
          def self.new = 1
        end
        class Shop
          def initialize = @item = Item.new
          def show = @item.label
        end
      RUBY

      expect(call_at("main.rb", 6)).to eq([:call, :bound, nil])
    end

    it "reads a constant alias a file outside the fold spells by its last segment inside the alias's namespace" do
      project({ "main.rb" => "module Loud\n  def label = 1\nend\nmodule NS\n  L = Loud\nend\nItem.new.label\n",
                "spec/helper.rb" => "module NS\n  [Item].each { |k| k.include(L) }\nend\n" },
              fold: %w[item.rb main.rb])

      expect(call_at("main.rb", 7)).to eq([:call, :unresolved, "surface.incomplete-hierarchy"])
    end

    it "names site.lower-bound-receiver for an ivar wherever a subclass exists, one including Comparable too (p1)" do
      project("main.rb" => <<~RUBY)
        class Factory
          def initialize = @item = Item.new
          def held = @item.label
        end
        class SubFactory < Factory
          include Comparable
        end
      RUBY

      expect(call_at("main.rb", 3)).to eq([:call, :unresolved, "site.lower-bound-receiver"])
    end

    it "names site.lower-bound-receiver for a receiver a parameter's call-site union types" do
      seed = { ["Shop", :show, :instance] => { x: Rigor::Type::Combinator.nominal_of("Item") } }
      project({ "main.rb" => "class Shop\n  def show(x) = x.label\nend\n" },
              tables: { param_inferred_types: seed })

      expect(call_at("main.rb", 2)).to eq([:call, :unresolved, "site.lower-bound-receiver"])
    end

    it "names site.plugin-answered for a call a plugin's dynamic_return types" do
      plugin_class = Class.new(Rigor::Plugin::Base) do
        manifest(id: "referencesledger", version: "0.1.0")
        dynamic_return(receivers: ["Item"], methods: [:label]) { |_call, _scope| Rigor::Type::Combinator.nominal_of("String") }
      end
      stub_const("ReferencesLedgerPlugin", plugin_class)
      services = Rigor::Plugin::Services.new(reflection: Rigor::Reflection, type: Rigor::Type::Combinator,
                                             configuration: Rigor::Configuration.new)
      environment = Rigor::Environment.new(
        rbs_loader: Rigor::Environment::RbsLoader.default,
        plugin_registry: Rigor::Plugin::Registry.new(plugins: [plugin_class.new(services: services)])
      )
      project({ "main.rb" => "Item.new.label\n" }, environment: environment)

      expect(call_at("main.rb", 1)).to eq([:call, :unresolved, "site.plugin-answered"])
    end

    it "names site.fragile-flow for a receiver rooted at a local a block of the same def writes" do
      project("main.rb" => <<~RUBY)
        def run
          item = Item.new
          [1].each { item = Item.new }
          item.label
        end
      RUBY

      expect(call_at("main.rb", 4)).to eq([:call, :unresolved, "site.fragile-flow"])
    end

    it "names site.unresolved-class for a class that does not answer the name, and for an Object receiver" do
      project("main.rb" => "class Other; end\nOther.new.label\n\"text\".label\nObject.new.label\n")

      expect([2, 3, 4].map { |line| call_at("main.rb", line) })
        .to all(eq([:call, :unresolved, "site.unresolved-class"]))
    end

    # A value its signature types as `Object` may be any class: here an `Item`, though the project reopens `Object`.
    it "names site.unresolved-class for an Object receiver where the project defines the name on Object" do
      project("main.rb" => <<~RUBY, "sig/factory.rbs" => "class Factory\n  def make: () -> Object\nend\n")
        class Object
          def label = "object"
        end
        class Factory
          def make = Item.new
        end
        Factory.new.make.label
      RUBY

      expect([call_at("main.rb", 7), rows_at("main.rb", 2)])
        .to eq([[:call, :unresolved, "site.unresolved-class"], [[:def, :bound, nil]]])
    end

    it "reads a lookup whose method's visibility the tables hold as contested as not closed" do
      project("main.rb" => "class Shown\n  def label = 1\n  private :label if ENV[\"HIDE\"]\nend\nShown.new.label\n")

      expect(call_at("main.rb", 5, target: "Shown#label")).to eq([:call, :unresolved, "surface.incomplete-hierarchy"])
    end

    it "reads a lookup that lands on a private method behind another receiver, or a protected one, as absent" do
      project("main.rb" => <<~RUBY)
        class Guarded
          private def label = "guarded"
          def method_missing(name, *) = name
          def respond_to_missing?(*) = true
          def own = self.label
        end
        class Shielded
          protected def label = "shielded"
          def method_missing(name, *) = name
          def respond_to_missing?(*) = true
          def peer(other) = other.label
        end
        Guarded.new.label
        Shielded.new.label
      RUBY

      targets = { 13 => "Guarded#label", 14 => "Shielded#label", 5 => "Guarded#label" }
      expect(targets.map { |line, target| call_at("main.rb", line, target: target) })
        .to eq([[:call, :unresolved, "site.forwarding-receiver"], [:call, :unresolved, "site.forwarding-receiver"],
                [:call, :bound, nil]])
    end

    it "reads a private the receiver's class sets on an inherited method, with no def of its own, as absent (v1)" do
      project("main.rb" => <<~RUBY)
        class Sub < Item
          private :label
          def method_missing(name, *) = "mm"
          def respond_to_missing?(*) = true
        end
        Sub.new.label
        class Pub < Item
          private :label
          public :label
        end
        Pub.new.label
      RUBY

      expect([call_at("main.rb", 6), call_at("main.rb", 11)])
        .to eq([[:call, :unresolved, "site.forwarding-receiver"], [:call, :bound, nil]])
    end

    it "reads a protected the receiver's class sets on an inherited method against that class, not the definer's" do
      project("item.rb" => "#{item}class Item\n  def peek = Sub.new.label\nend\n", "main.rb" => <<~RUBY)
        class Sub < Item
          protected :label
          def look = Sub.new.label
        end
      RUBY

      expect([call_at("item.rb", 6), call_at("main.rb", 3)])
        .to eq([[:call, :unresolved, "site.unresolved-class"], [:call, :bound, nil]])
    end

    it "names site.forwarding-receiver for a class whose method_missing may answer it" do
      project("main.rb" => "class Proxy\n  def method_missing(name, *) = name\nend\nProxy.new.label\n")

      expect(call_at("main.rb", 4)).to eq([:call, :unresolved, "site.forwarding-receiver"])
    end

    it "names site.split-receiver for lookups that land inside and outside the family" do
      project("main.rb" => "class Other\n  def label = 1\nend\n[Item.new, Other.new].sample.label\n")

      expect(call_at("main.rb", 4)).to eq([:call, :unresolved, "site.split-receiver"])
    end

    it "names site.forwarding-super for a super that reaches a method_missing" do
      project("main.rb" => <<~RUBY)
        class Proxy
          def method_missing(name, *) = name
        end
        class Loud < Proxy
          def label = super.upcase
        end
      RUBY

      expect(rows_at("main.rb", 5)).to include([:super, :unresolved, "site.forwarding-super"])
    end

    it "names site.open-mixin-self for a self call in a module whose includer set is open" do
      project("main.rb" => "module Bracketed\n  def show = label\nend\nItem.new.extend(Bracketed)\n")

      expect(call_at("main.rb", 2)).to eq([:call, :unresolved, "site.open-mixin-self"])
    end

    it "names site.paired-accessor for a compound write, whose other half is another name" do
      project("main.rb" => "item = Item.new\nitem.label += \"!\"\n")

      expect(call_at("main.rb", 2)).to eq([:compound_write, :unresolved, "site.paired-accessor"])
    end
  end

  describe "super rows" do
    it "is bound where the lookup past the def's owner lands in the family" do
      project("main.rb" => "class Loud < Item\n  def label = super.upcase\nend\n")

      expect(rows_at("main.rb", 2)).to contain_exactly([:def, :bound, nil], [:super, :bound, nil])
    end

    it "looks past a module's def on every includer's chain" do
      project("main.rb" => "module Loud\n  def label = super.upcase\nend\nclass Shout < Item\n  include Loud\nend\n")

      expect(rows_at("main.rb", 2)).to include([:super, :bound, nil])
    end

    it "lands a singleton super on the superclass's singleton side" do
      project("main.rb" => "class Base\n  def self.label = 1\nend\nclass Sub < Base\n  def self.label = super\nend\n")

      expect(rows_at("main.rb", 5, target: "Base.label")).to include([:super, :bound, nil])
    end

    it "is definer.unowned in a def no owner files" do
      project("main.rb" => "def patch(klass) = klass.class_eval { def label = super }\n")

      expect(rows_at("main.rb", 1)).to include([:super, :unresolved, "definer.unowned"])
    end

    it "is site.unknown-self inside a block of the def, which may be define_method's" do
      project("main.rb" => "class Loud < Item\n  def label = [1].map { super }\nend\n")

      expect(rows_at("main.rb", 2)).to include([:super, :unresolved, "site.unknown-self"])
    end
  end

  describe "definitions" do
    it "is definer.unowned for a def no owner files and for an open module's def, which may land in H" do
      project("main.rb" => <<~RUBY)
        def patch(klass) = klass.class_eval { def label = "eval" }
        module Shouting
          def label = super.upcase
        end
        x = Item.new
        x.extend(Shouting)
      RUBY

      expect([rows_at("main.rb", 1), rows_at("main.rb", 3).first])
        .to eq([[[:def, :unresolved, "definer.unowned"]], [:def, :unresolved, "definer.unowned"]])
    end

    it "keeps a call unresolved as definer.unowned while a def no owner files may define the name anywhere" do
      project("main.rb" => "def patch(klass) = klass.class_eval { def label = \"eval\" }\nItem.new.label\n")

      expect(call_at("main.rb", 2)).to eq([:call, :unresolved, "definer.unowned"])
    end

    it "keeps a call unresolved as surface.open where a removal taints its lookup, though the read is Known" do
      project("main.rb" => "class Sub < Item\n  def label = 1\n  remove_method :label\nend\nSub.new.label\n")

      expect(call_at("main.rb", 5, target: "Sub#label")).to eq([:call, :unresolved, "surface.open"])
    end

    it "is definer.outside-analysis for a def in a file the fold did not read" do
      project({ "spec/fake.rb" => "class Fake\n  def label = 1\nend\n" }, fold: ["item.rb"])

      expect(rows_at("spec/fake.rb", 2)).to eq([[:def, :unresolved, "definer.outside-analysis"]])
    end

    it "reads a module a constant alias or a copy names as open, so its def is unowned and no call is bound" do
      project("main.rb" => <<~RUBY)
        module Loud
          def label = "loud"
        end
        module Other
          Copy = Loud
        end
        L = Loud
        i = Item.new
        i.extend(L)
        [Item].each { |k| k.prepend(L) }
        i.singleton_class.include(Other::Copy)
        i.extend(Loud.dup)
        Item.new.label
      RUBY

      expect([rows_at("main.rb", 2), call_at("main.rb", 13)])
        .to eq([[[:def, :unresolved, "definer.unowned"]], [:call, :unresolved, "surface.incomplete-hierarchy"]])
    end

    it "opens every includer set for a mixin spelling no declared module names, in a method body too" do
      project("main.rb" => <<~RUBY)
        module Loud
          def label = "loud"
        end
        L = Loud
        class Wrap
          def wrap(k) = k.include(L)
        end
        Item.new.label
      RUBY

      expect([rows_at("main.rb", 2), call_at("main.rb", 8)])
        .to eq([[[:def, :unresolved, "definer.unowned"]], [:call, :unresolved, "surface.incomplete-hierarchy"]])
    end

    it "opens no includer set for a library constant path the project neither declares nor writes (rd, rs)" do
      project("main.rb" => <<~RUBY, "spec/spec_helper.rb" => <<~SPEC)
        module Loud
          def label = "loud"
        end
        class Log
          def setup(logger) = logger.extend(SomeGem::TaggedLogging)
        end
        Item.new.label
      RUBY
        RSpec.configure { |config| config.include FactoryBot::Syntax::Methods }
      SPEC

      expect(call_at("main.rb", 7)).to eq([:call, :bound, nil])
    end

    describe "a constant alias written outside paths: (b2, b4)" do
      let(:loud) { "module Loud\n  def label = 1\nend\n" }

      {
        "a constant write (b2)" => ["L = Loud\n", "[Item].each { |k| k.include(L) }\nItem.new.label\n"],
        "a write into a library's namespace (b2)" =>
          ["SomeGem::Helpers = Loud\n", "RSpec.configure { |c| c.include SomeGem::Helpers }\nItem.new.label\n"],
        "a literal const_set (b4)" =>
          ["Object.const_set(:L2, Loud)\n", "[Item].each { |k| k.include(L2) }\nItem.new.label\n"],
        "a write through a base no name reaches (b2)" =>
          ["target = Object\ntarget::L = Loud\n", "[Item].each { |k| k.include(L) }\nItem.new.label\n"],
        "a namespace an alias binds (b2)" =>
          ["NS = Loud\n", "[Item].each { |k| k.include(NS::Inner) }\nItem.new.label\n"],
        "a const_set of a computed name (b4)" =>
          ["def alias_as(name) = Object.const_set(name, Loud)\n",
           "RSpec.configure { |c| c.include FactoryBot::Syntax::Methods }\nItem.new.label\n"]
      }.each do |shape, (initializer, use)|
        it "reads a mixin of #{shape} as any module, so no call is bound" do
          project({ "main.rb" => loud + use, "config/initializers/alias.rb" => initializer },
                  fold: %w[item.rb main.rb])

          expect(call_at("main.rb", 5)).to eq([:call, :unresolved, "surface.incomplete-hierarchy"])
        end
      end
    end

    it "reads a spelling inside a namespace as the alias a corpus file writes under nested namespaces (b2)" do
      project({ "main.rb" => "module Loud\n  def label = 1\nend\nItem.new.label\n",
                "config/initializers/alias.rb" => "module Outer\n  module NS\n    L = Loud\n  end\nend\n",
                "spec/helper.rb" => "module Outer\n  [Item].each { |k| k.include(NS::L) }\nend\n" },
              fold: %w[item.rb main.rb])

      expect(call_at("main.rb", 4)).to eq([:call, :unresolved, "surface.incomplete-hierarchy"])
    end

    it "proves no def on Object, Kernel or BasicObject outside the family, every class's ancestors" do
      project("main.rb" => "module Labeled\n  def label = 1\nend\nclass Object\n  def label = 2\nend\n")

      expect(rows_at("main.rb", 5, target: "Labeled#label")).to eq([[:def, :unresolved, "definer.unowned"]])
    end

    it "takes a module a descendant includes into the family when it defines the name" do
      project("main.rb" => <<~'RUBY')
        module Loud
          def label = "loud:#{super}"
        end
        class Shout < Item
          include Loud
        end
        Shout.new.label
      RUBY

      expect(current.ledger("label", "Item#label").family.definers).to include(["Loud", :instance])
      expect([call_at("main.rb", 7), rows_at("main.rb", 2)])
        .to eq([[:call, :bound, nil], [[:def, :bound, nil], [:super, :bound, nil]]])
    end

    it "proves no def foreign, and lands no call outside the family, on a class whose superclass the tables lack" do
      project("main.rb" => <<~RUBY)
        def base_class = Item
        class Sub < base_class
          def label = "sub"
        end
        Anon = Class.new(Item) do
          def label = "anon"
        end
        Sub.new.label
        Anon.new.label
      RUBY

      expect([rows_at("main.rb", 3), rows_at("main.rb", 6)]).to all(eq([[:def, :unresolved, "definer.unowned"]]))
      expect([8, 9].map { |line| call_at("main.rb", line) })
        .to all(eq([:call, :unresolved, "surface.incomplete-hierarchy"]))
    end

    it "keeps every bound row unresolved while some chain of the project is cut" do
      chain = (1..101).map { |i| "module M#{i}; include M#{i - 1}; end" }.join("\n")
      project("main.rb" => "module M0; def other = 1; end\n#{chain}\nclass Deep; include M101; end\nItem.new.label\n")

      expect(call_at("main.rb", 104)).to eq([:call, :unresolved, "surface.incomplete-hierarchy"])
    end

    it "keeps every call unresolved while an open module outside the family defines the name" do
      project("main.rb" => "module Loud\n  def label = 1\nend\n[Item].each { |k| k.prepend(Loud) }\nItem.new.label\n")

      expect(call_at("main.rb", 5)).to eq([:call, :unresolved, "surface.incomplete-hierarchy"])
    end

    it "keeps every call unresolved while a module of a file the fold did not read is open and defines the name" do
      project({ "main.rb" => "Item.new.label\n",
                "spec/loud.rb" => "module Loud\n  def label = 1\nend\n[Item].each { |k| k.prepend(Loud) }\n" },
              fold: %w[item.rb main.rb])

      expect(call_at("main.rb", 1)).to eq([:call, :unresolved, "surface.incomplete-hierarchy"])
    end

    it "keeps a call that would be foreign unresolved while a module of the family has an open includer set" do
      project("main.rb" => <<~RUBY)
        module Labeled
          def label = 1
        end
        Object.new.extend(Labeled)
        class Other
          def label = 2
        end
        Other.new.label
      RUBY

      expect(call_at("main.rb", 8, target: "Labeled#label")).to eq([:call, :unresolved, "surface.incomplete-hierarchy"])
    end
  end

  describe "rows the world does not type" do
    it "reads a signature word as mention.unparsed" do
      project("sig/item.rbs" => "class Item\n  def label: () -> String\nend\n", "main.rb" => "Item.new.label\n")

      expect(rows_at("sig/item.rbs", 2)).to eq([[:rbs_word, :unresolved, "mention.unparsed"]])
    end

    it "reads a call row of a file the typing deadline left untyped as world.incomplete, the cursor's file typed" do
      project({ "a.rb" => "Item.new.label\n", "b.rb" => "Item.new.label\n" }, typing_deadline: 0, cursor_rel: "b.rb")

      expect([call_at("a.rb", 1), call_at("b.rb", 1)])
        .to eq([[:call, :unresolved, "world.incomplete"], [:call, :bound, nil]])
    end

    it "counts the typing deadline from the request's start" do
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      project({ "a.rb" => "Item.new.label\n" }, typing_deadline: 60, typing_started_at: started - 61)

      expect(call_at("a.rb", 1)).to eq([:call, :unresolved, "world.incomplete"])
    end

    # Issue #3723 — the seconds `untimed` answers (one-time builds) are not counted against the deadline.
    it "does not count the seconds untimed answers" do
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      timing = { typing_deadline: 60, typing_started_at: started - 61, untimed: -> { 30 } }
      project({ "a.rb" => "Item.new.label\n" }, **timing)

      expect(call_at("a.rb", 1)).to eq([:call, :bound, nil])
    end

    it "reads an unsaved buffer's open rows as world.unsaved" do
      project({ "main.rb" => "Item.new.label\n" }, unsaved: ["main.rb"])

      expect(call_at("main.rb", 1)).to eq([:call, :unresolved, "world.unsaved"])
    end
  end

  describe ".cursor" do
    it "names a def's owner and sides" do
      project("main.rb" => "Item.new.label\n")

      expect(current.cursor("label", "item.rb", 2)).to eq([[["Item", :instance]], nil])
    end

    it "names the definer a call lands on, and the reason where its receiver or its lookup stands on none" do
      project("main.rb" => "Item.new.label\ndef show(x) = x.label\nclass Other; end\nOther.new.label\n")

      expect([1, 2, 4].map { |line| current.cursor("label", "main.rb", line) })
        .to eq([[[["Item", :instance]], nil], [nil, "site.untyped-receiver"], [nil, "site.unresolved-class"]])
    end

    it "refuses a call whose definers lie in two families" do
      project("main.rb" => "class Other\n  def label = 1\nend\n[Item.new, Other.new].sample.label\n")

      expect(current.cursor("label", "main.rb", 4)).to eq([nil, "site.split-receiver"])
    end
  end
end
