# frozen_string_literal: true

require "spec_helper"

# Issue #3517 — a local bound straight from a no-argument `pop` on a core `Array` carries the `:popped_element` mark
# (`StatementEvaluator#bind_local_write` through `Inference::PoppedElement`, `Scope#with_popped_element_mark`), and
# `call.possible-nil-receiver` withholds the `nil` it would otherwise report through
# `DeclarationSourcedGuard.withholds_nil?`. The value keeps its `E | nil` type: only the report is withheld, so a lost
# mark falls back to the report master made.
#
# Each snippet is indexed against an empty scope (with the core RBS), as `nil_receiver_spec.rb` does, and the rule is
# asked of every call in it.
#
# Mutation-proved: each condition of the stamp was removed in turn and an example here failed, except these guards,
# which no input distinguishes (one line on why each):
#
# - the `pop_shaped?` pre-check in `PoppedElement.stamps?`: it only keeps the typing off every other write; the
#   verdict below it answers the same.
# - `call.arguments.nil?`: `pop(n)` answers an `Array`, never `nil`, so its write is no nil-bearing union to mark.
# - `call.block.nil?`: Ruby ignores a block given to `pop`, so the answer is the same; the stamp keeps to the spelling
#   the issue names.
# - `return false if call.receiver.nil?`: a receiver-less `pop` types its receiver from `nil`, which is no `Array`,
#   so "does not mark a receiver-less pop in a reopened Array" passes without it.
# - the `NilClass` branch of `nil_free_member?`: no arm here types as `Nominal[NilClass]` rather than `nil`.
# - the `Top` and `NilClass` branches of `element_nil_free?`: no array here has a `top` or `Nominal[NilClass]` element.
# - the top-level return of `core_array_pop?` in `stamps?`: it only keeps a non-`pop` call from being typed again; the
#   verdict below it answers the same.
RSpec.describe "the popped-element mark on a local bound from Array#pop" do
  def calls_in(node, found = [])
    found << node if node.is_a?(Prism::CallNode)
    node.compact_child_nodes.each { |child| calls_in(child, found) }
    found
  end

  def index(source, environment: nil)
    program = Prism.parse(source).value
    scope = environment ? Rigor::Scope.empty(environment: environment) : Rigor::Scope.empty
    [program, Rigor::Inference::ScopeIndexer.index(program, default_scope: scope)]
  end

  # The lines of `source` the nil-receiver rule reports.
  def reported_lines(source, environment: nil)
    program, scope_index = index(source, environment: environment)
    sites = Rigor::Analysis::CheckRules::LexicalMethodSites.new(program)
    calls_in(program).filter_map do |call|
      facts = Rigor::Analysis::CheckRules::CallFacts.new(call, scope_index)
      call.location.start_line if Rigor::Analysis::CheckRules::NilReceiver.diagnostic("mem.rb", call, facts, sites)
    end
  end

  # The scope at the `succ` call of `source`, and the type of its receiver there.
  def at_succ(source, environment: nil)
    program, scope_index = index(source, environment: environment)
    call = calls_in(program).find { |c| c.name == :succ }
    scope = scope_index[call]
    [scope, scope.type_of(call.receiver)]
  end

  def marked_at_succ?(source, environment: nil)
    at_succ(source, environment: environment).first.declaration_sourced?(:popped_element, :v)
  end

  def wrap(body) = "def t(c)\n#{body}  v.succ\nend\n"

  describe "a local bound from a core Array#pop" do
    it "is not reported, and still types with nil (the #3517 repro)" do
      source = wrap("  xs = [1, 2, 3]\n  v = xs.pop\n")
      expect(reported_lines(source)).to eq([])
      expect(at_succ(source).last.describe).to eq("1 | 2 | 3 | nil")
    end

    it "is marked on a nominal Array receiver" do
      source = wrap("  xs = \"1 2\".split.map(&:to_i)\n  v = xs.pop\n")
      expect([marked_at_succ?(source), reported_lines(source)]).to eq([true, []])
    end

    it "is marked through parentheses" do
      expect(reported_lines(wrap("  xs = [1, 2]\n  v = (xs.pop)\n"))).to eq([])
    end

    it "is marked through a ternary whose other arm is nil-free" do
      expect(reported_lines(wrap("  xs = [1, 2]\n  v = c ? xs.pop : 7\n"))).to eq([])
    end

    it "is marked through an elsif chain whose other arms are nil-free" do
      expect(reported_lines(wrap("  xs = [1, 2]\n  v = if c then xs.pop elsif c.nil? then 7 else 8 end\n"))).to eq([])
    end

    it "is marked through an if/else whose arms both pop" do
      expect(reported_lines(wrap("  xs = [1, 2]\n  ys = [3]\n  v = if c then xs.pop else ys.pop end\n"))).to eq([])
    end
  end

  describe "a nil of the program's own" do
    it "still reports a ternary whose other arm is nil" do
      expect(reported_lines(wrap("  xs = [1, 2]\n  v = c ? xs.pop : nil\n"))).to eq([4])
    end

    it "still reports an elsif chain that ends in nil" do
      expect(reported_lines(wrap("  xs = [1, 2]\n  v = if c then xs.pop elsif c.nil? then 7 else nil end\n")))
        .to eq([4])
    end

    it "still reports an arm whose value is untyped" do
      expect(reported_lines(wrap("  xs = [1, 2]\n  v = c ? xs.pop : c.itself\n"))).to eq([4])
    end

    it "still reports an arm of several statements, judged by its last" do
      expect(reported_lines(wrap("  xs = [1, 2]\n  v = if c then xs.pop else 7; nil end\n"))).to eq([4])
    end

    # The arm is judged in the scope before the write, where `y` is still `1`; only a single-statement arm is read.
    it "still reports an arm of several statements whose last one is nil only after its own write" do
      expect(reported_lines(wrap("  xs = [1, 2]\n  y = 1\n  v = if c then xs.pop else y = nil; y end\n"))).to eq([5])
    end

    it "still reports an if without an else" do
      expect(reported_lines(wrap("  xs = [1, 2]\n  v = (xs.pop if c)\n"))).to eq([4])
    end

    it "still reports a ternary whose predicate writes a local" do
      expect(reported_lines(wrap("  xs = [1, 2]\n  v = (y = c) ? xs.pop : 7\n"))).to eq([4])
    end

    it "still reports after a conditional rebinding (an asymmetric join drops the mark)" do
      source = wrap("  xs = [1, 2]\n  v = xs.pop\n  v = nil if c\n")
      expect([marked_at_succ?(source), reported_lines(source)]).to eq([false, [5]])
    end

    it "still reports after a nil test the program handles and falls through" do
      expect(reported_lines(wrap("  xs = [1, 2]\n  v = xs.pop\n  (puts if v.nil?)\n"))).to eq([5])
    end

    it "still reports after a block writes nil to the local" do
      expect(reported_lines(wrap("  xs = [1, 2]\n  v = xs.pop\n  [1].each { v = nil }\n"))).to eq([5])
    end

    it "keeps the mark on a symmetric join" do
      source = wrap("  xs = [1, 2]\n  if c then v = xs.pop else v = xs.pop end\n")
      expect(marked_at_succ?(source)).to be(true)
    end

    it "does not transfer the mark to a copy" do
      source = "def t\n  xs = [1, 2]\n  w = xs.pop\n  v = w\n  v.succ\nend\n"
      expect([marked_at_succ?(source), reported_lines(source)]).to eq([false, [5]])
    end
  end

  describe "a pop that is not a core Array's no-argument pop" do
    it "does not mark `&.pop`" do
      expect(marked_at_succ?(wrap("  xs = [1, 2]\n  v = xs&.pop\n"))).to be(false)
    end

    it "does not mark `pop(n)`" do
      expect(marked_at_succ?(wrap("  xs = [1, 2]\n  v = xs.pop(1).first\n"))).to be(false)
    end

    it "does not mark a project class's own pop" do
      source = "class Stack\n  def pop = [nil, 1].sample\nend\n#{wrap("  v = Stack.new.pop\n")}"
      expect([marked_at_succ?(source), reported_lines(source)]).to eq([false, [6]])
    end

    it "does not mark an implicit-self pop" do
      source = "class Stack < Array\n  def t\n    v = pop\n    v.succ\n  end\nend\n"
      expect(marked_at_succ?(source)).to be(false)
    end

    it "does not mark a receiver-less pop in a reopened Array" do
      source = "class Array\n  def t\n    v = pop\n    v.succ\n  end\nend\n"
      expect(marked_at_succ?(source)).to be(false)
    end

    it "does not mark under a project source's own Array#pop" do
      source = "class Array\n  def pop\n    rand > 0.5 ? nil : 1\n  end\nend\n#{wrap("  xs = [1, 2]\n  v = xs.pop\n")}"
      expect([marked_at_succ?(source), reported_lines(source)]).to eq([false, [9]])
    end

    it "does not mark Thread::Queue#pop" do
      expect(marked_at_succ?(wrap("  q = Thread::Queue.new\n  v = q.pop\n"))).to be(false)
    end

    it "does not mark a pop that answers nil alone" do
      expect(marked_at_succ?(wrap("  xs = [nil]\n  v = xs.pop\n"))).to be(false)
    end

    it "does not mark a pop on an empty tuple, whose element is unknown" do
      expect(marked_at_succ?(wrap("  xs = []\n  v = xs.pop\n"))).to be(false)
    end

    it "does not mark under a `pre_eval:` reopen of Array#pop (ADR-17)" do
      patches = Rigor::Inference::ProjectPatchedMethods
      entry = patches::Entry.new(class_name: "Array", method_name: :pop, kind: :instance,
                                 source_path: "patch.rb", source_line: 1)
      environment = Rigor::Environment.for_project(project_patched_methods: patches.new(entries: [entry]))
      source = wrap("  xs = [1, 2]\n  v = xs.pop\n")
      expect(marked_at_succ?(source, environment: environment)).to be(false)
    end
  end

  # Review round 1 of #3770: an element `nil` is the program's own, so a receiver whose element type holds one is not
  # stamped; `shift` and `first` on the same receivers are the controls (they report on master too).
  describe "a receiver whose element may be nil" do
    def lines_of(body) = reported_lines("def t\n#{body}end\n")

    it "still reports a tuple with a nil element" do
      expect(lines_of("  arr = [1, nil, 3]\n  n = arr.pop\n  n.succ\n")).to eq([4])
    end

    it "still reports an Array whose element type holds nil" do
      expect(lines_of("  names = gets.to_s.split.map { |s| s[/\\d+/] }\n  n = names.pop\n  n.upcase\n")).to eq([4])
    end

    it "still reports a tuple of nilable elements" do
      expect(lines_of("  opt = [gets, gets]\n  o = opt.pop\n  o.upcase\n")).to eq([4])
    end

    it "still reports an Array.new whose block may answer nil" do
      expect(lines_of("  xs = Array.new(3) { rand > 0.5 ? nil : 1 }\n  v = xs.pop\n  v.succ\n")).to eq([4])
    end

    it "leaves shift and first reporting on such receivers" do
      expect(lines_of("  arr = [1, nil, 3]\n  n = arr.shift\n  n.succ\n")).to eq([4])
      expect(lines_of("  names = gets.to_s.split.map { |s| s[/\\d+/] }\n  n = names.first\n  n.upcase\n")).to eq([4])
    end
  end

  # Review round 1 of #3770: a write on a back edge (`v = nil` in a block body or before a `retry`) is absorbed by the
  # `E | nil` the entry already binds, so no rebind drops the mark; the block entry and the retry re-entry drop it.
  describe "a write the local's read may follow on a back edge" do
    def lines_of(body) = reported_lines("def t(n)\n  xs = gets.to_s.chars\n  v = xs.pop\n#{body}end\n")

    it "reports again in a block that writes the local" do
      expect(lines_of("  n.times do\n    v.upcase\n    v = nil\n  end\n")).to eq([5])
    end

    it "reports again in a loop whose write is absorbed by the element type" do
      expect(lines_of("  loop do\n    v.upcase\n    v = ENV[\"k\"]\n    break if n > 3\n  end\n")).to eq([5])
    end

    it "reports again in a begin the rescue retries" do
      expect(lines_of(<<~RUBY)).to eq([5])
        begin
          v.upcase
          v = nil
          raise "x" if n > 1
        rescue StandardError
          retry
        end
      RUBY
    end

    it "reports again in a lambda called twice" do
      expect(lines_of("  f = lambda do\n    v.upcase\n    v = nil\n  end\n  f.call\n  f.call\n")).to eq([5])
    end

    it "reports again in a block that writes the local with another pop (the drop is by name)" do
      expect(lines_of("  n.times do\n    v.upcase\n    v = xs.pop\n  end\n")).to eq([5])
    end

    it "reports again in a block that writes the local with ||=" do
      expect(lines_of("  n.times do\n    v.upcase\n    v ||= \"z\"\n  end\n")).to eq([5])
    end
  end
end
