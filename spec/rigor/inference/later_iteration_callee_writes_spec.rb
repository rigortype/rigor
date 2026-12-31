# frozen_string_literal: true

require "spec_helper"

# Issue #4492 — three places read a literal's first contents although a project method had changed the object: a
# second pass of a `for` body, a loop body before a call that is handed `**h`, `&h` or `*a`, and the code after a call
# that is part of a larger expression. Each shape is paired with a callee that writes nothing, or a body that carries
# nothing, which must keep reporting.
RSpec.describe "Callee writes a later read must see", type: :runner do
  def reports(body, rule = "call.undefined-method")
    source = <<~RUBY
      class Sample
        def fill(x) = x[0] = "s"
        def look(x) = x.size
        def fill_values(_n, **kw) = kw.each_value { |v| v[0] = "s" }
        def fill_yielded(_n, &b) = b.call(:k)[0] = "s"
        def pass(*, k: nil) = k
        def run(other, xs)
          #{body}
        end
      end
    RUBY
    analyze(source).diagnostics.select { |row| row.rule == rule }.map(&:message)
  end

  let(:nil_report) { [/undefined method `upcase' for nil/] }

  describe "a call inside a larger expression" do
    {
      "another call's argument" => "pass(%s(h))",
      "an argument of an argument" => "pass(pass(%s(h)))",
      "a keyword's value" => "pass(k: %s(h))",
      "an argument to another receiver" => "other.pass(%s(h))",
      "an array element" => "x = [%s(h)]",
      "a hash value" => "x = { a: %s(h) }",
      "an interpolation" => "x = \"\#{%s(h)}\"",
      "the condition of an operand" => "pass(%s(h) ? 1 : 2)",
      "a rescue modifier" => "%s(h) rescue nil",
      "a written rescue modifier" => "x = (%s(h) rescue nil)",
      "parentheses in an argument" => "pass((%s(h); 1))"
    }.each do |shape, call|
      it "floors the local #{shape} hands to a method that writes it" do
        body = "h = {}\n#{call}\nh[0].upcase"
        expect(reports(body.sub("%s", "fill"))).to eq([])
        expect(reports(body.sub("%s", "look"))).to match(nil_report)
      end
    end

    it "floors the elements of a local it hands on as a splat" do
      expect(reports("h = [{}]\npass(fill(*h))\nh[0][0].upcase")).to eq([])
      expect(reports("h = [{}]\npass(look(*h))\nh[0][0].upcase")).to match(nil_report)
    end

    it "types a later operand from the scope the call left" do
      expect(reports("h = {}\npass(fill(h), h[0].upcase)")).to eq([])
      expect(reports("h = {}\npass(look(h), h[0].upcase)")).to match(nil_report)
    end
  end

  describe "a loop body that hands on what a local holds" do
    loops = {
      "each" => "xs.each { |j| %s }",
      "while" => "j = 0\nwhile (j += 1) < 3\n%s\nend",
      "for" => "for j in [1, 2]\n%s\nend"
    }
    loops.each do |kind, template|
      it "does not read the literal's contents on a later pass of `#{kind}`" do
        ["fill_values(1, **h)", "fill_yielded(1, &h)"].each do |call|
          body = "h = { k: {} }\n#{template.sub('%s') { "h[:k][0].upcase if j == 2; #{call}" }}"
          expect(reports(body)).to eq([])
        end
        list = "h = [{}]\n#{template.sub('%s') { 'h[0][0].upcase if j == 2; fill(*h)' }}"
        expect(reports(list)).to eq([])
        expect(reports(list.sub("fill", "look"))).to match(nil_report)
      end
    end

    it "counts no `**h` as a store into the local" do
      body = "h = {}\nr = ENV.keys.map { |w| fill_values(1, **h); h[w] ||= w }\nr.nope"
      expect(reports(body)).to eq(["undefined method `nope' for Array[String]"])
    end

    it "keeps the keys, which the callee cannot change" do
      expect(reports("h = { k: {} }\nxs.each { h[:zz].upcase; fill_values(1, **h) }")).to match(nil_report)
    end
  end

  describe "a `for` body that rebinds a local" do
    it "reads what an earlier pass left, as a `while` body does" do
      expect(reports("h = nil\nfor j in [1, 2]\nh.size if j == 2\nh = {}\nend")).to eq([])
      expect(reports("h = nil\nfor j in [1, 2]\nh[0].upcase if j == 2\nfill(h ||= {})\nend")).to eq([])
      expect(reports("a = b = nil\nfor j in [1, 2, 3]\na.size if j == 3\na = b\nb = 's'\nend")).to eq([])
      expect(reports("@q = nil\nfor j in [1, 2]\n@q.size if j == 2\n@q = 's'\nend")).to eq([])
    end

    it "does not fold a condition on a counter to its first passes" do
      rule = "flow.always-truthy-condition"
      expect(reports("n = 0\nfor j in xs\nn += 1\nend\npass(1) if n == 2", rule)).to eq([])
      expect(reports("n = 0\nfor j in xs\nj\nend\npass(1) if n == 2", rule)).not_to be_empty
    end

    it "still reports a local no pass changes" do
      expect(reports("h = nil\nfor j in [1, 2]\nh.upcase if j == 2\ng = {}\nend")).to match(nil_report)
      expect(reports("h = nil\nfor j in [1, 2]\nh.upcase if j == 2\nh = nil\nend")).to match(nil_report)
    end

    # `ENV.to_h["b"]` is typed without its nil, which the engine marks as a guess; the mark must follow the value from
    # `v` into `w`, which the next pass sets.
    it "keeps the doubt about a lookup that a later pass copies" do
      body = "h = ENV.to_h\nv = 'z'\nw = 'q'\nfor i in xs\nw = v\nv = h['b']\nend\na = w.nil?\npass(1) if a"
      expect(reports(body, "flow.always-truthy-condition")).to eq([])
    end

    it "carries no write of the index, which each iteration binds" do
      body = "i = nil\nfor i in [1, 2]\ni.succ\ni = nil if i == 1\nend"
      expect(reports(body) + reports(body, "call.possible-nil-receiver")).to eq([])
    end

    # `seen === l` runs a match for a Regexp `seen` only, which the widened `seen` of a later pass might be.
    it "keeps `$1` past a body whose later passes may match, as past a `while` body" do
      body = "return unless other =~ /(a)/\nseen = nil\nfor l in xs\nnext if seen === l\nseen = l\nend\n" \
             "m = $1\nm.upcase"
      expect(reports(body, "call.possible-nil-receiver")).to eq([])
      matched = body.sub("next if seen === l", "/(b)/ =~ l")
      expect(reports(matched, "call.possible-nil-receiver")).not_to be_empty
    end

    it "gives a carried local its widened type past the loop" do
      expect(reports("n = 0\nfor j in [1, 2, 3]\nn += j\nend\nn.nope")).to eq(["undefined method `nope' for Integer"])
    end
  end
end
