# cell: top/names/table
# assumption: none
# ruby: fold
# ruby -w: method redefined (data_path)
# today: flow.always-truthy-condition@12:falsey
# note: the eval's target is conf.class, not the lexical class. Ruby: fold
class Conf; def data_path = :conf; def run = data_path; end
class Loader
  def load(conf) = conf.class.class_eval { define_method(:data_path) { :loud } }
end
Loader.new.load(Conf.new)
puts "fold" if Conf.new.run == :loud
