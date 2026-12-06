# frozen_string_literal: true

# The verb table of the surface-write model (ADR-137): what every method of `Module` and `Class`, every method
# the main object answers on its own, and the `Kernel` / `BasicObject` evaluators do to what `C#n` dispatches
# to. `spec/tool/surface_write_verbs_spec.rb` holds the table to the interpreter: it lists the methods of a
# clean child Ruby and fails on one this table does not classify, on one it classifies that Ruby no longer has,
# and on a Ruby whose minor version is not REVIEWED_AT. A Ruby bump therefore stops here until each new method
# has a row.
#
# The classes:
#
# - `:ancestry`   writes an ancestor list (`include`, `prepend`, `extend`).
# - `:table`      writes a method table under a name it is given.
# - `:visibility` rewrites the visibility a name answers with; with a name the receiver inherits, Ruby files an
#                 entry on the receiver's own table.
# - `:opener`     runs a block or a string with `self` (and, for the class forms, the default definee) set to
#                 the receiver, so the writes inside it land there.
# - `:evaluator`  runs a string as a program.
# - `:fresh`      makes a class or module no constant names yet.
# - `:hook`       is called by Ruby when a write happens, and may be called by hand.
# - `:carrier`    hands a verb on without spelling it at the call: a computed `send`, a method object.
# - `:constant`   names, renames or hides a constant, which is how a write's target is spelled.
# - `:refinement` belongs to Ruby refinements (ADR-121), which this model does not cover.
# - `:reader`     reads and writes nothing.
# - `:inert`      writes something no dispatch reads.
module SurfaceWriteCensus
  module Verbs
    REVIEWED_AT = "4.0"

    WRITE_CLASSES = %i[ancestry table visibility opener evaluator].freeze
    CLASSES = (WRITE_CLASSES + %i[fresh hook carrier constant refinement reader inert]).freeze

    MODULE = {
      ancestry: %i[include prepend],
      table: %i[alias_method attr attr_accessor attr_reader attr_writer define_method module_function remove_method
                undef_method],
      visibility: %i[private private_class_method protected public public_class_method],
      opener: %i[class_eval class_exec module_eval module_exec refine],
      fresh: %i[initialize initialize_clone],
      hook: %i[append_features const_added const_missing extend_object extended included method_added
               method_removed method_undefined prepend_features prepended],
      carrier: %i[instance_method public_instance_method],
      constant: %i[autoload const_set deprecate_constant private_constant public_constant remove_const],
      refinement: %i[refinements using],
      reader: %i[< <= <=> == === > >= ancestors autoload? class_variable_defined? class_variable_get
                 class_variables const_defined? const_get const_source_location constants include?
                 included_modules inspect instance_methods method_defined? name private_instance_methods
                 private_method_defined? protected_instance_methods protected_method_defined?
                 public_instance_methods public_method_defined? singleton_class? to_s
                 undefined_instance_methods],
      inert: %i[class_variable_set freeze remove_class_variable ruby2_keywords set_temporary_name]
    }.freeze

    CLASS = {
      fresh: %i[initialize new],
      hook: %i[inherited],
      reader: %i[allocate attached_object subclasses superclass]
    }.freeze

    # The methods the main object answers on its own singleton class: a top-level `include M` writes `Object`.
    MAIN = {
      ancestry: %i[include],
      table: %i[define_method],
      visibility: %i[private public],
      refinement: %i[using],
      reader: %i[inspect to_s],
      inert: %i[ruby2_keywords]
    }.freeze

    # The methods of `Kernel` and `BasicObject` that write, open, evaluate, carry or are called as hooks. The two
    # modules are not classified whole: what `Kernel` holds depends on what the process has required.
    KERNEL = {
      ancestry: %i[extend],
      table: %i[define_singleton_method],
      evaluator: %i[eval],
      fresh: %i[clone dup],
      carrier: %i[binding method public_method public_send send singleton_method],
      reader: %i[singleton_class]
    }.freeze

    BASIC_OBJECT = {
      opener: %i[instance_eval instance_exec],
      hook: %i[method_missing singleton_method_added singleton_method_removed singleton_method_undefined],
      carrier: %i[__send__]
    }.freeze

    TABLES = { "Module" => MODULE, "Class" => CLASS, "main" => MAIN, "Kernel" => KERNEL,
               "BasicObject" => BASIC_OBJECT }.freeze

    # A write verb the census does not count, and why. The spec holds every verb of a write class to be either
    # counted or listed here.
    UNCOUNTED = {
      module_function: "copies names onto the module's own singleton; a receiverless statement of a module body, " \
                       "which the indexer attributes itself",
      private: "visibility is outside the consult's verb set; the classifier slice of #3774 decides",
      protected: "as `private`",
      public: "as `private`",
      private_class_method: "as `private`",
      public_class_method: "as `private`",
      refine: "its block is the body of a refinement, counted as the `refinement` target of the writes inside it",
      eval: "counted as `eval=` in a project's header line and not as a row: its target is whatever the string " \
            "opens (assumption NE)"
    }.freeze

    module_function

    def class_of(owner, name) = TABLES.fetch(owner).find { |_klass, names| names.include?(name) }&.first

    def names(owner) = TABLES.fetch(owner).values.flatten

    # Every verb of a write class, over every owner.
    def write_verbs
      TABLES.values.flat_map { |table| table.values_at(*WRITE_CLASSES).compact.flatten }.uniq
    end
  end
end
