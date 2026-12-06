# ADR-112 WD1: `@extrbs` lines opt a file in with no magic comment and no `@rbs` line, in each form the tag takes.
class Refined
  # @extrbs return: non-empty-string
  def name = "x"

  # @extrbs (non-empty-string s, ?Integer[1..10], k: :a | :b) -> positive-int
  def measure(s, n = 1, k:) = 1

  # @extrbs order: :asc | :desc
  # @extrbs %a{pure}
  def sort(order, limit) = order

  # @extrbs n: positive_int
  def take(n) = n

  # @extrbs return:
  #   Array[String]
  def lines = []

  def unannotated(x) = x
end
