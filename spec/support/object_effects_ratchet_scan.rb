# frozen_string_literal: true

require "prism"

# ADR-135 I3's source ratchet, in ADR-132 WD5's form: where `lib/` spells a list of selectors the object-effects table
# rows, outside the table itself. Read by `spec/rigor/effects/object_effects_ratchet_spec.rb`.
#
# A *selector list* is a literal collection whose Symbol literals name two or more selectors the table has a row for
# (on any class, either side): an Array literal (`%i[]`, `[...]`), the arguments of a `Set[...]` call, the keys of a
# Hash literal, or the conditions of a `when` clause. A String names a class or a file far more often than a selector
# here, so only Symbols count. A list nested in another counts once, at the outermost. A row is one site: the innermost
# `def` or constant assignment that encloses the list, keyed `"path#name"` with the path relative to `lib/`
# (`"path#<file>"` outside both), and it counts the lists there.
module ObjectEffectsRatchetScan
  TABLE = "rigor/effects/object_effects.rb"
  LIB = File.expand_path("../../lib", __dir__)

  # Counts every selector list the visitor reaches into `rows`, keyed by the enclosing site.
  class Visitor < Prism::Visitor
    def initialize(path, rows, vocabulary)
      super()
      @path = path
      @rows = rows
      @vocabulary = vocabulary
      @sites = []
      @depth = 0
    end

    def visit_def_node(node) = within(node.name) { super }
    def visit_constant_write_node(node) = within(node.name) { super }
    def visit_constant_path_write_node(node) = within(node.target.name) { super }
    def visit_constant_or_write_node(node) = within(node.name) { super }

    def visit_array_node(node) = list(node.elements) { super }
    def visit_when_node(node) = list(node.conditions) { super }
    def visit_hash_node(node) = list(node.elements.grep(Prism::AssocNode).map(&:key)) { super }

    def visit_call_node(node)
      return super unless set_literal?(node)

      list(node.arguments&.arguments || []) { super }
    end

    private

    def within(name)
      @sites.push(name)
      yield
    ensure
      @sites.pop
    end

    # Counts `elements` as one list when two or more name a selector, unless an enclosing list already counted.
    def list(elements)
      counted = @depth.zero? && elements.count { |element| selector?(element) } >= 2
      if counted
        key = "#{@path}##{@sites.last || '<file>'}"
        @rows[key] += 1
        @depth += 1
      end
      yield
    ensure
      @depth -= 1 if counted
    end

    def selector?(node)
      node.is_a?(Prism::SymbolNode) && @vocabulary.include?(node.unescaped)
    end

    def set_literal?(node)
      node.name == :[] && node.receiver.is_a?(Prism::ConstantReadNode) && node.receiver.name == :Set
    end
  end

  module_function

  # `{ "path#site" => count }` over `sources` (`{ relative_path => source }`), sorted by key.
  def scan(sources, vocabulary)
    rows = Hash.new(0)
    sources.each { |path, source| Prism.parse(source).value.accept(Visitor.new(path, rows, vocabulary)) }
    rows.sort.to_h
  end

  # Every `lib/` file but the table's reader, relative to `lib/`.
  def lib_sources(root = LIB)
    Dir.glob(File.join(root, "**", "*.rb")).filter_map do |path|
      relative = path.delete_prefix("#{root}/")
      [relative, File.read(path, encoding: Encoding::UTF_8)] unless relative == TABLE
    end.sort.to_h
  end

  # Every selector the table has a row for, as Strings, but a capitalised one: `Kernel#Array` and its kin share their
  # spelling with the class they convert to, and a list of class names is no selector list.
  def vocabulary(table)
    selectors = table.rows.values.flat_map { |owners| owners.values.flat_map(&:keys) }
    selectors.map(&:to_s).grep_v(/\A[A-Z]/).to_set
  end
end
