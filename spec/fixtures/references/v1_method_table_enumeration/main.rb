class Report
  def section_intro = "Intro"
  def section_body = "Body"

  def render
    self.class.public_instance_methods(false).grep(/\Asection_/).sort.map { |m| "#{m}: #{public_send(m)}" }
  end
end

puts Report.new.render
puts Report.new.section_intro
