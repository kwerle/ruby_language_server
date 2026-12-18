# frozen_string_literal: true

require 'active_record'

module RubyLanguageServer
  module ScopeData
    # The Scope class is basically a container with context.
    # It is used to track top & bottom line, variables in this scope, constants, and children - which could be functions, classes, blocks, etc.  Anything that adds scope.
    class Scope < Base
      has_many :variables, dependent: :destroy
      belongs_to :code_file # , optional: false
      belongs_to :parent, class_name: 'Scope', optional: true
      has_many :children, class_name: 'Scope', foreign_key: :parent_id

      validate :bottom_line_ge_top_line, unless: :root_scope?

      scope :method_scopes, -> { where(class_type: TYPE_METHOD) }
      scope :for_line, ->(line) { where('top_line <= ? AND bottom_line >= ?', line, line).or(where(parent_id: nil)) }
      scope :by_path_length, -> { order(Arel.sql('length(path) DESC')) }

      # The separators between a scope's path and its children's (see JoinHash).
      DESCENDANT_SEPARATORS = JoinHash.values_at(TYPE_MODULE, TYPE_METHOD, TYPE_BLOCK).uniq.freeze
      # attr_accessor :top_line        # first line
      # attr_accessor :bottom_line     # last line
      # attr_accessor :parent          # parent scope
      # attr_accessor :constants       # constants declared in this scope
      # attr_accessor :name            # method
      # attr_accessor :superclass_name # superclass name
      # attr_accessor :included_modules # names from include and prepend, an array or nil

      def self.build(parent = nil, type = TYPE_ROOT, name = '', top_line = 1, column = 1, bottom_line = nil) # rubocop:disable Metrics/ParameterLists
        full_name = [parent&.full_name, name].compact.join(JoinHash[type])
        create!(
          parent:,
          top_line:,
          column:,
          bottom_line:,
          name:,
          path: full_name,
          class_type: type
        )
      end

      def full_name
        path # @full_name || @name
      end

      def depth
        return 0 if path.blank?

        scope_parts.count
      end

      # Self and all descendents, in the same file.
      def self_and_descendants
        Scope.where(id:).or(descendants)
      end

      # Every scope nested inside this one, in the same file. A descendant's path is this
      # path followed by a separator (::, #, >), so Foo's descendants include Foo::Bar and
      # Foo#baz but not FooBar. % and _ in the path match literally.
      def descendants
        same_file = Scope.where(code_file_id:)
        return same_file.where.not(id:) if root_scope?

        prefix = self.class.sanitize_sql_like(path)
        patterns = DESCENDANT_SEPARATORS.map { |separator| "#{prefix}#{self.class.sanitize_sql_like(separator)}%" }
        same_file.where((["path LIKE ? ESCAPE '\\'"] * patterns.length).join(' OR '), *patterns)
      end

      # The modules and classes whose methods this one has, in about the order Ruby looks
      # them up: included modules, the last one first, each followed by its own ancestors,
      # then the superclass and its ancestors. Prepended modules are treated as included.
      # Each scope is listed once, so a cycle ends, and the walk stops max_depth levels deep.
      # A class or module defined in several files has one scope per file, and each is listed.
      def ancestor_scopes(max_depth: 20)
        ancestors = []
        append_ancestors(self, ancestor_edges(max_depth), Set[id], ancestors)
        ancestors
      end

      # What this scope's include, prepend and superclass names may refer to, in lookup
      # order: [paths to try, first match wins; class_type] for each.
      # Inside Foo::Bar, an included Helpers is Foo::Bar::Helpers, Foo::Helpers or Helpers.
      # superclass_name was qualified with the enclosing namespace when parsed (Foo::Bar for
      # `class Nar < Bar` inside Foo), so its leading namespaces are dropped one at a time.
      def ancestor_references
        namespace = path.to_s.split('::')
        references = Array(included_modules).reverse.map do |name|
          [namespace.length.downto(0).map { |length| [*namespace.first(length), name].join('::') }, TYPE_MODULE]
        end
        return references if superclass_name.blank?

        parts = superclass_name.split('::')
        references << [parts.each_index.map { |index| parts[index..].join('::') }, TYPE_CLASS]
      end

      # Where to look for this class or module's inherited methods: [scope, class_method
      # value to match] pairs, in ancestor_scopes order, for class_method_filter (true for
      # class methods, false for instance methods, nil for either). A superclass's methods are
      # inherited as they are. An included module gives its instance methods, and its
      # ClassMethods module's instance methods as class methods; the module's own def self.
      # methods aren't inherited.
      def ancestor_lookups(class_method_filter)
        return [] unless class_or_module_scope?

        ancestors = ancestor_scopes
        class_methods = class_method_filter == false ? {} : Scope.class_methods_scopes_for(ancestors.select(&:module_scope?))
        ancestors.flat_map do |ancestor|
          next [[ancestor, class_method_filter]] if ancestor.class_scope?

          lookups = []
          lookups << [ancestor, false] unless class_method_filter == true
          lookups + class_methods.fetch(ancestor.id, []).map { |class_methods_scope| [class_methods_scope, false] }
        end
      end

      # The children named name of this scope or, if it has none, of the first of its
      # ancestor_lookups that has any, with one query for all of them.
      def own_or_inherited_children_named(name, class_method_filter)
        lookups = [[self, class_method_filter], *ancestor_lookups(class_method_filter)]
        children = Scope.where(parent_id: lookups.map { |scope, _filter| scope.id }.uniq, name:).group_by(&:parent_id)
        lookups.each do |scope, filter|
          matches = children.fetch(scope.id, [])
          matches = matches.select { |child| child.class_method == filter } unless filter.nil?
          return matches if matches.any?
        end
        []
      end

      # { module id => its ClassMethods module scopes }, in one query. Rails concerns (and the
      # older base.extend(ClassMethods) idiom) make a module's ClassMethods the class
      # methods of the class that includes it. class_methods do ... end is parsed as one too.
      def self.class_methods_scopes_for(modules)
        return {} if modules.empty?

        found = where(path: modules.map { |scope| "#{scope.path}::ClassMethods" }, class_type: TYPE_MODULE).group_by(&:path)
        modules.to_h { |scope| [scope.id, found.fetch("#{scope.path}::ClassMethods", [])] }
      end

      def class_scope?
        class_type == TYPE_CLASS
      end

      def module_scope?
        class_type == TYPE_MODULE
      end

      def class_or_module_scope?
        class_scope? || module_scope?
      end

      def root_scope?
        class_type == TYPE_ROOT
      end

      def block_scope?
        class_type == TYPE_BLOCK
      end

      # Not a block or root
      def named_scope?
        [TYPE_MODULE, TYPE_CLASS, TYPE_METHOD, TYPE_VARIABLE].include?(class_type)
      end

      # Get parameters as an array of hashes
      def parsed_parameters
        return [] unless parameters.present?

        JSON.parse(parameters)
      rescue JSON::ParserError
        []
      end

      private

      # { scope id => the scopes its references resolve to (see ancestor_references) }, for
      # this scope and its ancestors up to max_depth levels, with one query per level.
      def ancestor_edges(max_depth)
        edges = {}
        frontier = [self]
        max_depth.times do
          break if frontier.empty?

          references = frontier.to_h { |scope| [scope, scope.ancestor_references] }
          paths = references.values.flatten(1).flat_map(&:first).uniq
          found = paths.empty? ? {} : Scope.where(path: paths, class_type: [TYPE_CLASS, TYPE_MODULE]).group_by { |scope| [scope.path, scope.class_type] }
          references.each { |scope, scope_references| edges[scope.id] = resolve_references(scope, scope_references, found) }
          frontier = references.keys.flat_map { |scope| edges[scope.id] }.uniq.reject { |scope| edges.key?(scope.id) }
        end
        edges
      end

      # Each reference's scopes: those at its first path that has any.
      def resolve_references(scope, references, found)
        references.flat_map do |paths, class_type|
          paths.lazy.map { |path| found.fetch([path, class_type], []).reject { |match| match.id == scope.id } }.find(&:any?) || []
        end.uniq
      end

      # Appends scope's ancestors to ancestors depth first, skipping any already in seen.
      def append_ancestors(scope, edges, seen, ancestors)
        edges.fetch(scope.id, []).each do |ancestor|
          next unless seen.add?(ancestor.id)

          ancestors << ancestor
          append_ancestors(ancestor, edges, seen, ancestors)
        end
      end

      def scope_parts
        path&.split(/#{JoinHash.values.reject(&:blank?).uniq.join('|')}/)
      end

      def bottom_line_ge_top_line
        errors.add(:bottom_line, 'must be greater than or equal to top line') if bottom_line && top_line && bottom_line < top_line
      end
    end
  end
end
