# frozen_string_literal: true

# The verb table of the surface-write model (ADR-137): what every method of `Module`, `Class`, `Kernel`,
# `BasicObject` and `Binding`, and every method the main object answers on its own, does to what `C#n`
# dispatches to. `spec/tool/surface_write_verbs_spec.rb` holds the table to the interpreter: it lists the
# methods of a child Ruby with RubyGems off and fails on one this table does not classify, on one it classifies
# that Ruby no longer has, and on a Ruby whose minor version is not in REVIEWED_AT. A Ruby bump therefore stops
# here until each new method has a row. The tables hold the methods of every reviewed Ruby; ADDED_IN and
# REMOVED_IN name the ones only some of them have.
#
# The classes:
#
# - `:ancestry`   writes an ancestor list (`include`, `prepend`, `extend`).
# - `:table`      writes a method table under a name it is given.
# - `:visibility` rewrites the visibility a name answers with. It is a table write: with a name the receiver
#                 inherits, Ruby files an entry on the receiver's own table and the receiver becomes the owner.
# - `:opener`     runs a block or a string with `self` (and, for the class forms, the default definee) set to
#                 the receiver, so the writes inside it land there.
# - `:evaluator`  runs a string or a file as a program.
# - `:fresh`      makes a class or module no constant names yet.
# - `:hook`       is called by Ruby, when a write happens or when a lookup fails, and may be called by hand.
# - `:carrier`    hands a verb on without spelling it at the call: a computed `send`, a method object.
# - `:constant`   names, renames or hides a constant, which is how a write's target is spelled.
# - `:refinement` belongs to Ruby refinements (ADR-121), which this model does not cover.
# - `:reader`     reads and writes nothing.
# - `:inert`      writes something no dispatch reads.
# - `:other`      has nothing to do with dispatch (`puts`, `sleep`).
module SurfaceWriteCensus
  module Verbs
    REVIEWED_AT = %w[4.0 4.1].freeze

    WRITE_CLASSES = %i[ancestry table visibility opener evaluator].freeze
    CLASSES = (WRITE_CLASSES + %i[fresh hook carrier constant refinement reader inert other]).freeze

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
      constant: %i[autoload autoload_relative const_set deprecate_constant private_constant public_constant
                   remove_const],
      refinement: %i[refinements using],
      reader: %i[< <= <=> == === > >= ancestors autoload? class_variable_defined? class_variable_get
                 class_variables const_defined? const_get const_source_location constants descendants
                 include? included_modules inspect instance_methods method_defined? name private_instance_methods
                 private_method_defined? protected_instance_methods protected_method_defined?
                 public_instance_methods public_method_defined? singleton_class? to_s
                 undefined_instance_methods],
      inert: %i[class_variable_set freeze remove_class_variable ruby2_keywords set_temporary_name]
    }.freeze

    CLASS = {
      fresh: %i[clone dup initialize new],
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

    KERNEL = {
      ancestry: %i[extend],
      table: %i[define_singleton_method],
      evaluator: %i[eval load require require_relative],
      fresh: %i[clone dup initialize_clone initialize_copy initialize_dup],
      hook: %i[respond_to_missing?],
      carrier: %i[binding method public_method public_send send singleton_method],
      constant: %i[autoload autoload_relative],
      reader: %i[!~ <=> === __callee__ __dir__ __method__ autoload? block_given? caller caller_locations class
                 eql? frozen? global_variables hash inspect instance_of? instance_variable_defined?
                 instance_variable_get instance_variables instance_variables_to_inspect is_a? iterator? itself
                 kind_of? local_variables methods nil? object_id private_methods protected_methods
                 public_methods respond_to? singleton_class singleton_methods to_s],
      inert: %i[freeze instance_variable_set remove_instance_variable set_trace_func trace_var untrace_var],
      other: %i[Array Complex Float Hash Integer Pathname Rational String ` abort at_exit catch display enum_for
                exec exit exit! fail fork format gets lambda loop open p pp print printf proc putc puts raise rand
                readline readlines select sleep spawn sprintf srand syscall system tap test then throw to_enum
                trap warn yield_self]
    }.freeze

    BASIC_OBJECT = {
      opener: %i[instance_eval instance_exec],
      hook: %i[method_missing singleton_method_added singleton_method_removed singleton_method_undefined],
      carrier: %i[__send__],
      reader: %i[! != == __id__ equal?],
      other: %i[initialize]
    }.freeze

    # `binding` hands out the object whose `eval` runs a string with another frame's `self` and definee.
    BINDING = {
      evaluator: %i[eval irb],
      fresh: %i[clone dup],
      reader: %i[implicit_parameter_defined? implicit_parameter_get implicit_parameters local_variable_defined?
                 local_variable_get local_variables receiver source_location],
      inert: %i[local_variable_set]
    }.freeze

    TABLES = { "Module" => MODULE, "Class" => CLASS, "main" => MAIN, "Kernel" => KERNEL,
               "BasicObject" => BASIC_OBJECT, "Binding" => BINDING }.freeze

    # The methods a reviewed Ruby lacks: absent before the version ADDED_IN names, and from the one REMOVED_IN names.
    ADDED_IN = {
      "Module" => { autoload_relative: "4.1", descendants: "4.1" },
      "Class" => { clone: "4.1", dup: "4.1" },
      "Kernel" => { autoload_relative: "4.1" }
    }.freeze
    REMOVED_IN = { "Class" => { initialize: "4.1" } }.freeze

    # A write verb the census does not count, and why. The spec holds every verb of a write class to be either
    # counted or listed here.
    UNCOUNTED = {
      module_function: "with names, copies them onto the module's own singleton, over a singleton def of the " \
                       "same name. The receiverless call with literal names in a module body is a statement the " \
                       "indexer attributes itself; no other form is counted yet",
      private: "a `table` row that bears on `:visibility` (ADR-137 WD1). The receiverless call with literal " \
               "names in a class body is a statement the indexer attributes itself; a call on another " \
               "receiver, through `send`, or with a computed name is not, and is not counted yet (#3785)",
      protected: "as `private`",
      public: "as `private`",
      private_class_method: "as `private`, on the singleton side",
      public_class_method: "as `private`, on the singleton side",
      refine: "its block is the body of a refinement, counted as the `refinement` target of the writes inside it",
      eval: "counted as `eval=` in a project's header line and not as a row: its target is whatever the string " \
            "opens (assumption NE)",
      irb: "an interactive `eval`",
      load: "runs a file: one under the analysed paths is read as itself, generated code is assumption NE, " \
            "and a gem's is assumption NX",
      require: "as `load`",
      require_relative: "as `load`"
    }.freeze

    module_function

    def class_of(owner, name) = TABLES.fetch(owner).find { |_klass, names| names.include?(name) }&.first

    # The methods the table says `owner` holds on Ruby `version` (`"4.1.0"`).
    def names(owner, version)
      running = Gem::Version.new(version)
      added = ADDED_IN.fetch(owner, {})
      removed = REMOVED_IN.fetch(owner, {})
      TABLES.fetch(owner).values.flatten.reject do |name|
        (added.key?(name) && running < Gem::Version.new(added[name])) ||
          (removed.key?(name) && running >= Gem::Version.new(removed[name]))
      end
    end

    # Every verb of a write class, over every owner.
    def write_verbs
      TABLES.values.flat_map { |table| table.values_at(*WRITE_CLASSES).compact.flatten }.uniq
    end
  end
end
