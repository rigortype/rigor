# cell: bounded/every/table
# assumption: none
# ruby: loud
# ruby -w: none
# today: call.wrong-arity@10
# note: definer-keyed rule: the replacement takes an argument the inherited def does not. Ruby prints loud.
class Base; def greet = :base; end
class Page < Base; end
[Page].each { |k| k.send(:define_method, %w[greet].first) { |x| x } }
puts Page.new.greet(:loud)
