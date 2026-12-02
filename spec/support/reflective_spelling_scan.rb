# frozen_string_literal: true

require "prism"

# ADR-132 WD5's source ratchet: where `lib/` writes a reflective spelling outside the seam
# (`lib/rigor/source/reflective_call.rb`). Read by `spec/rigor/source/reflective_spelling_ratchet_spec.rb`.
#
# A row is one site: the innermost `def` or constant assignment that encloses the spelling, keyed
# `"path#name"` with the path relative to `lib/` (`"path#<file>"` outside both). A row counts:
#
# - `sender` / `reader` / `binder` — Symbol and String literals that name a sender (`send`, `__send__`,
#   `public_send`), a handle reader (`method`, `public_method`, `singleton_method`, `instance_method`,
#   `public_instance_method`) or a binder (`bind`, `bind_call`). A `"send"` and a `:send` count alike.
# - `invoker` — a `call` / `[]` / `===` call whose receiver is a handle-reader call (`x.method(:m).call`). An
#   invoker name alone is too common to count.
# - `role` — a reference to a `Spellings` role constant (`ReflectiveCall::Spellings::DEFINERS`).
# - `copy` / `node_new` — a node minted outside the parser: a `.copy(…)` call, or `Prism::XNode.new`. WD2.3 keeps
#   the view from minting; this keeps the minting that exists from spreading.
module ReflectiveSpellingScan
  SENDERS = %w[send __send__ public_send].freeze
  READERS = %w[method public_method singleton_method instance_method public_instance_method].freeze
  BINDERS = %w[bind bind_call].freeze
  INVOKERS = %i[call [] ===].freeze
  SEAM = "rigor/source/reflective_call.rb"
  LIB = File.expand_path("../../lib", __dir__)

  # Counts every spelling the visitor reaches into `rows`, keyed by the enclosing site.
  class Visitor < Prism::Visitor
    def initialize(path, rows)
      super()
      @path = path
      @rows = rows
      @sites = []
    end

    def visit_def_node(node) = within(node.name) { super }
    def visit_constant_write_node(node) = within(node.name) { super }
    def visit_constant_path_write_node(node) = within(node.target.name) { super }
    def visit_constant_or_write_node(node) = within(node.name) { super }

    def visit_symbol_node(node)
      literal(node.unescaped)
      super
    end

    def visit_string_node(node)
      literal(node.unescaped)
      super
    end

    def visit_call_node(node)
      count(:invoker) if INVOKERS.include?(node.name) && handle_reader?(node.receiver)
      count(:copy) if node.name == :copy && node.receiver
      count(:node_new) if node.name == :new && prism_node_class?(node.receiver)
      super
    end

    def visit_constant_path_node(node)
      count(:role) if spellings_role?(node)
      super
    end

    private

    def within(name)
      @sites.push(name)
      yield
    ensure
      @sites.pop
    end

    def count(kind)
      key = "#{@path}##{@sites.last || '<file>'}"
      @rows[key][kind] += 1
    end

    def literal(text)
      if SENDERS.include?(text) then count(:sender)
      elsif READERS.include?(text) then count(:reader)
      elsif BINDERS.include?(text) then count(:binder)
      end
    end

    def handle_reader?(node)
      node.is_a?(Prism::CallNode) && READERS.include?(node.name.name)
    end

    def prism_node_class?(node)
      node.is_a?(Prism::ConstantPathNode) && node.name.end_with?("Node") && node.parent.is_a?(Prism::ConstantReadNode) &&
        node.parent.name == :Prism
    end

    def spellings_role?(node)
      parent = node.parent
      (parent.is_a?(Prism::ConstantReadNode) || parent.is_a?(Prism::ConstantPathNode)) && parent.name == :Spellings
    end
  end

  module_function

  # `{ "path#site" => { kind => count } }` over `sources` (`{ relative_path => source }`), kinds sorted.
  def scan(sources)
    rows = Hash.new { |hash, key| hash[key] = Hash.new(0) }
    sources.each { |path, source| Prism.parse(source).value.accept(Visitor.new(path, rows)) }
    rows.sort.to_h { |key, counts| [key, counts.sort.to_h] }
  end

  # Every `lib/` file but the seam, relative to `lib/`.
  def lib_sources
    Dir.glob(File.join(LIB, "**", "*.rb")).sort.filter_map do |path|
      relative = path.delete_prefix("#{LIB}/")
      [relative, File.read(path, encoding: Encoding::UTF_8)] unless relative == SEAM
    end.to_h
  end
end
