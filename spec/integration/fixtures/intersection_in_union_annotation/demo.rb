# Issue #3515 — a union in a type-argument position holds the intersection `non-empty-lowercase-string`, though
# none of its members holds `non-empty-string` or `lowercase-string` alone. The argument and the returned tuple
# are accepted; a Symbol element is still rejected.

class Labels
  def slug = "abc"
  def take(x) = nil
  def slugs = [slug]
end

labels = Labels.new
labels.take([labels.slug])
labels.take([1, labels.slug])
labels.take([:abc]) # rigor:disable argument-type-mismatch
