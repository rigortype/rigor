# frozen_string_literal: true

require "digest"
require "prism"

# ADR-132 WD5 — the spelling matrix behind `spec/rigor/inference/reflective_spelling_matrix_spec.rb`.
#
# Rows are spellings of one call, columns are sites: one per place in `lib/` that recognises a reflective spelling
# itself (a row of the source ratchet, `spec/rigor/source/reflective_spelling_ratchet_spec.rb`). A column names the
# method it is about (`target`), the arguments that method takes (`args`), the program the call sits in, and how to
# read the site's answer for that program. Each row is spelled at each receiver ({RECEIVERS}) and compared with the
# `direct` row at the same receiver: a cell is "same as the direct call" or a declared exception.
#
# A site that is a private method is observed through the nearest public entry point that reaches it (WD5).
module ReflectiveSpellingMatrix
  # The receiver a row is spelled at. `self_node` is the text the bound receiver of a `bind_call` row takes.
  Receiver = Data.define(:id, :prefix, :self_text)
  RECEIVERS = [
    Receiver.new(id: :implicit, prefix: "", self_text: "self"),
    Receiver.new(id: :self, prefix: "self.", self_text: "self"),
    Receiver.new(id: :constant, prefix: "K.", self_text: "K"),
    Receiver.new(id: :local, prefix: "o.", self_text: "o")
  ].freeze

  # `id => [template, category]`. In a template `%<r>s` is the receiver prefix, `%<t>s` the target name, `%<a>s` the
  # arguments with a leading `, ` (empty when there are none), `%<b>s` the arguments alone, and `%<s>s` the text of
  # the receiver as a value. The `own_send` row is `send_symbol` in a program whose prelude defines `send`.
  ROWS = {
    direct: ["%<r>s%<t>s(%<b>s)", :direct],
    send_symbol: ["%<r>ssend(:%<t>s%<a>s)", :sender],
    dunder_send_symbol: ["%<r>s__send__(:%<t>s%<a>s)", :sender],
    public_send_symbol: ["%<r>spublic_send(:%<t>s%<a>s)", :public_send],
    send_string: ["%<r>ssend(\"%<t>s\"%<a>s)", :string_name],
    public_send_string: ["%<r>spublic_send(\"%<t>s\"%<a>s)", :string_name],
    dunder_send_string: ["%<r>s__send__(\"%<t>s\"%<a>s)", :string_name],
    send_invalid_bytes: ["%<r>ssend(\"\\xff\"%<a>s)", :no_literal_name],
    send_interpolated: ["%<r>ssend(\"\#{prefix}%<t>s\"%<a>s)", :no_literal_name],
    send_computed: ["%<r>ssend(name%<a>s)", :no_literal_name],
    send_splat: ["%<r>ssend(*names)", :no_literal_name],
    dunder_send_invalid_bytes: ["%<r>s__send__(\"\\xff\"%<a>s)", :no_literal_name],
    dunder_send_interpolated: ["%<r>s__send__(\"\#{prefix}%<t>s\"%<a>s)", :no_literal_name],
    dunder_send_computed: ["%<r>s__send__(name%<a>s)", :no_literal_name],
    public_send_invalid_bytes: ["%<r>spublic_send(\"\\xff\"%<a>s)", :no_literal_name],
    public_send_interpolated: ["%<r>spublic_send(\"\#{prefix}%<t>s\"%<a>s)", :no_literal_name],
    send_send: ["%<r>ssend(:send, :%<t>s%<a>s)", :nested],
    send_public_send: ["%<r>ssend(:public_send, :%<t>s%<a>s)", :nested],
    public_send_send: ["%<r>spublic_send(:send, :%<t>s%<a>s)", :nested],
    method_call: ["%<r>smethod(:%<t>s).call(%<b>s)", :handle],
    public_method_call: ["%<r>spublic_method(:%<t>s).call(%<b>s)", :handle],
    bind_call: ["Mod.instance_method(:%<t>s).bind_call(%<s>s%<a>s)", :handle],
    bind_then_call: ["Mod.instance_method(:%<t>s).bind(%<s>s).call(%<b>s)", :handle],
    symbol_block: ["[%<s>s].each(&:%<t>s)", :block_pass],
    method_block: ["items.each(&%<r>smethod(:%<t>s))", :block_pass],
    public_method_block: ["items.each(&%<r>spublic_method(:%<t>s))", :block_pass],
    own_send: ["%<r>ssend(:%<t>s%<a>s)", :own_send]
  }.freeze

  # The prelude a column's program receives for the `own_send` row: a class body (or file) that defines its own `send`.
  OWN_SEND_PRELUDE = "def send(*args) = nil\n"

  # One site. `program` is a format string with `%<call>s` where the call goes and `%<prelude>s` where a definition
  # of `send` may go (both required); `observe` is called with the program text and the node the call parsed to (the
  # outermost node at the call's span), and maps them to a value that compares with `==` and whose `inspect` is the same
  # in every run (true/false, a Symbol, an Array of Strings, …).
  Column = Data.define(:site, :target, :args, :program, :observe)

  @columns = []

  class << self
    attr_reader :columns

    # Declares a column. `site` is the source ratchet's `"path#site"` key it observes.
    def column(site, target:, program:, args: "", &observe)
      raise ArgumentError, "#{site}: program needs %<call>s and %<prelude>s" unless
        program.include?("%<call>s") && program.include?("%<prelude>s")

      @columns << Column.new(site: site, target: target, args: args, program: program, observe: observe)
    end

    # The call `row` spells for `column` at `receiver`.
    def spell(column, row, receiver)
      template, = ROWS.fetch(row)
      arguments = column.args
      format(template, r: receiver.prefix, t: column.target, a: arguments.empty? ? "" : ", #{arguments}",
                       b: arguments, s: receiver.self_text)
    end

    def program(column, row, receiver) = program_and_node(column, row, receiver).first

    # The program text and the node its call parsed to: the smallest node that starts where the call does and covers
    # its text (a block the program writes after the call belongs to the call node).
    def program_and_node(column, row, receiver)
      prelude = row == :own_send ? OWN_SEND_PRELUDE : ""
      call = spell(column, row, receiver)
      before, = column.program.split("%<call>s", 2)
      start = format(before, prelude: prelude).bytesize
      source = format(column.program, call: call, prelude: prelude)
      [source, node_at(Prism.parse(source).value, start, call.bytesize)]
    end

    def node_at(node, start, length)
      best = nil
      visit = lambda do |each|
        location = each.location
        return if location.start_offset > start || location.end_offset < start + length

        best = each if location.start_offset == start && (best.nil? || location.length <= best.location.length)
        each.compact_child_nodes.each(&visit)
      end
      visit.call(node)
      best
    end

    # `{ "row@receiver" => answer }` for every cell of `column`. An observation that raises answers
    # `"raised ExceptionClass"`, so a site that crashes on a spelling is pinned too.
    def answers(column)
      ROWS.keys.product(RECEIVERS).to_h do |row, receiver|
        source, node = program_and_node(column, row, receiver)
        answer = begin
          column.observe.call(source, node)
        rescue StandardError => e
          "raised #{e.class}"
        end
        ["#{row}@#{receiver.id}", answer]
      end
    end

    # The direct row's answers at each receiver for a call of a name no site knows, the matrix's positive control.
    def control_answers(column)
      control = column.with(target: :zz_unrelated_call)
      RECEIVERS.map do |receiver|
        source, node = program_and_node(control, :direct, receiver)
        control.observe.call(source, node)
      rescue StandardError => e
        "raised #{e.class}"
      end
    end

    # `{ row => [receiver ids] }` of the cells that differ from the direct call at the same receiver.
    def divergences(answers)
      ROWS.keys.each_with_object({}) do |row, out|
        next if row == :direct

        differing = RECEIVERS.filter_map do |receiver|
          receiver.id if answers["#{row}@#{receiver.id}"] != answers["direct@#{receiver.id}"]
        end
        out[row] = differing unless differing.empty?
      end
    end

    # A short digest of every answer, so a cell that changes from one divergent answer to another still moves the pin.
    # Over `inspect`, which spells an answer holding invalid bytes (an effects edge named `"\xFF"`) where JSON raises.
    def digest(answers) = Digest::SHA256.hexdigest(answers.sort.to_h.inspect)[0, 12]

    # Parses `source` and answers the first `Prism::CallNode` named `name` (pre-order), or nil.
    def first_call(source, name)
      found = nil
      walk = lambda do |node|
        return if found || !node.is_a?(Prism::Node)

        if node.is_a?(Prism::CallNode) && node.name == name
          found = node
          return
        end
        node.compact_child_nodes.each(&walk)
      end
      walk.call(Prism.parse(source).value)
      found
    end
  end
end
