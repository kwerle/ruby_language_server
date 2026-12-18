# frozen_string_literal: true

require 'rbs'

module RubyLanguageServer
  # Ruby's core classes and modules (String, Array, Kernel, ...), read from the RBS core
  # signatures and stored as ordinary scopes, so completion and hover know about them.
  #
  # The .rbs files are inside the container, where the editor can't open them, so these
  # scopes store no location: no code file and no lines. Go-to-definition only returns
  # records with a code file, so it leaves them out, and hover still finds them.
  module CoreIndex
    # Signatures say ::String for a top-level name. Drop the leading :: so hover reads
    # like Ruby. A :: after a name (File::Stat) stays.
    TOP_LEVEL_PREFIX = /(?<![\w\]])::(?=[A-Za-z_])/

    # The call-seq block rdoc puts at the top of each comment.
    RDOC_HEADER = /\A\s*<!--.*?-->\s*/m

    # A core method or alias to store. kind is :instance, :singleton or :singleton_instance
    # (self?., a module_function, which is both).
    class CoreMethod
      attr_reader :name, :kind, :overloads, :comment

      def initialize(name, kind, overloads, comment)
        @name = name
        @kind = kind
        @overloads = overloads
        @comment = comment
      end

      # Whether it's on side, :instance or :singleton.
      def on?(side)
        [side, :singleton_instance].include?(kind)
      end

      # The class_method column for each row: a self?. method gets one of each.
      def class_method_values
        { instance: [false], singleton: [true] }.fetch(kind, [false, true])
      end
    end

    class << self
      # For the background scan, after the project's files, which matter more. A failure is
      # logged: the project index still works without core. Set
      # RUBY_LANGUAGE_SERVER_CORE_INDEX=false to skip it (the specs do).
      def index_project
        return if ENV['RUBY_LANGUAGE_SERVER_CORE_INDEX'] == 'false'

        ActiveRecord::Base.connection_pool.with_connection { load! }
      rescue StandardError => e
        RubyLanguageServer.logger.error("Couldn't index Ruby core classes: #{e.class}: #{e}\n#{e.backtrace * "\n"}")
      end

      # Stores the core scopes, unless they are already stored. only limits it to some
      # classes and modules, like %w[String Integer], so specs don't store all of core.
      def load!(only: nil)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        classes = only ? class_entries.slice(*only) : class_entries
        ActiveRecord::Base.transaction do
          # next, not return, so the transaction commits as usual.
          next if loaded?

          class_ids = insert_class_scopes(classes)
          rows = classes.flat_map { |path, entry| method_rows(path, class_ids.fetch(path), entry) }
          rows.each_slice(1000) { |slice| ScopeData::Scope.insert_all!(slice) }
        end
        elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
        RubyLanguageServer.logger.info("Indexed Ruby core classes in #{elapsed.round(2)}s")
      end

      # Core scopes are the only ones with a signature.
      def loaded?
        ScopeData::Scope.where(code_file_id: nil).where.not(signature: nil).exists?
      end

      private

      # { 'File::Stat' => entry }. An entry can be declared in several files, and lists each
      # declaration. Parsing the signatures takes
      # a couple of seconds, so it's done once per process.
      def class_entries
        @class_entries ||= begin
          loader = RBS::EnvironmentLoader.new(core_root: RBS::EnvironmentLoader::DEFAULT_CORE_ROOT)
          RBS::Environment.from_loader(loader).class_decls.transform_keys { |type_name| type_name.to_s.delete_prefix('::') }
        end
      end

      # Inserts one scope per class or module, a level of nesting at a time so each parent's
      # id is known. Returns { path => id }.
      def insert_class_scopes(classes)
        ids = {}
        classes.group_by { |path, _entry| path.count(':') }.sort.each do |_depth, level|
          rows = level.map { |path, entry| class_row(path, entry, ids) }
          ScopeData::Scope.insert_all!(rows)
          ids.merge!(ScopeData::Scope.where(code_file_id: nil, path: level.map(&:first)).pluck(:path, :id).to_h)
        end
        ids
      end

      def class_row(path, entry, ids)
        declarations = declarations_of(entry)
        namespace, _, name = path.rpartition('::')
        {
          parent_id: ids[namespace],
          name:,
          path:,
          class_type: declarations.first.is_a?(RBS::AST::Declarations::Module) ? ScopeData::Base::TYPE_MODULE : ScopeData::Base::TYPE_CLASS,
          superclass_name: superclass_name(declarations, namespace),
          documentation: declarations.filter_map { |declaration| documentation(declaration.comment) }.first
        }
      end

      def declarations_of(entry)
        declarations = []
        entry.each_decl { |declaration| declarations << declaration }
        declarations
      end

      # Qualified with the namespace the way the parser does it (see PendingScope#assign_superclass_name),
      # so Scope#ancestor_references falls back to outer namespaces.
      def superclass_name(declarations, namespace)
        super_class = declarations.filter_map { |declaration| declaration.try(:super_class) }.first
        return nil if super_class.nil?

        written = super_class.name.to_s
        return written.delete_prefix('::') if written.start_with?('::') || namespace.empty?

        "#{namespace}::#{written}"
      end

      # Every method and alias in the class's declarations. A method declared in more than one
      # file is stored once, with the overloads from all of them.
      def method_rows(class_path, class_id, entry)
        members = declarations_of(entry).flat_map(&:members)
        methods = core_methods(members.grep(RBS::AST::Members::MethodDefinition))
        aliases = members.grep(RBS::AST::Members::Alias).filter_map { |alias_member| aliased_method(alias_member, methods) }
        (methods + aliases).uniq { |method| [method.name, method.kind] }.flat_map do |method|
          method_rows_for(class_path, class_id, method)
        end
      end

      # One CoreMethod per name and kind, merging the overloads declared in different files.
      def core_methods(definitions)
        definitions.group_by { |definition| [definition.name, definition.kind] }.map do |(name, kind), group|
          CoreMethod.new(name, kind, group.flat_map(&:overloads), group.filter_map(&:comment).first)
        end
      end

      # The method alias_member names, as a CoreMethod of the alias's own kind, or nil. The
      # original is found on the same side, instance or singleton, and a self?. method
      # (module_function) is on both.
      def aliased_method(alias_member, methods)
        side = alias_member.singleton? ? :singleton : :instance
        original = methods.find { |method| method.name == alias_member.old_name && method.on?(side) }
        CoreMethod.new(alias_member.new_name, side, original.overloads, original.comment) if original
      end

      def method_rows_for(class_path, class_id, method)
        method.class_method_values.map do |class_method|
          {
            parent_id: class_id,
            name: method.name.to_s,
            path: "#{class_path}#{ScopeData::Base::JoinHash[ScopeData::Base::TYPE_METHOD]}#{method.name}",
            class_type: ScopeData::Base::TYPE_METHOD,
            class_method:,
            parameters: parameters(method.overloads.first&.method_type)&.to_json,
            signature: method.overloads.map { |overload| readable(overload.method_type.to_s) }.join("\n"),
            documentation: documentation(method.comment)
          }
        end
      end

      # The first overload's parameters, in the { name:, type: } form the parser stores.
      def parameters(method_type)
        function = method_type&.type
        return nil unless function.is_a?(RBS::Types::Function)

        params = function.required_positionals.map { |param| { name: param_name(param), type: 'required' } }
        params += function.optional_positionals.map { |param| { name: param_name(param), type: 'optional' } }
        params << { name: "*#{param_name(function.rest_positionals)}", type: 'rest' } if function.rest_positionals
        params += function.trailing_positionals.map { |param| { name: param_name(param), type: 'required' } }
        params += function.required_keywords.keys.map { |key| { name: "#{key}:", type: 'keyword' } }
        params += function.optional_keywords.keys.map { |key| { name: "#{key}:", type: 'keyword' } }
        params << { name: "**#{param_name(function.rest_keywords)}", type: 'keyword_rest' } if function.rest_keywords
        params << { name: '&block', type: 'block' } if method_type.block
        params.presence
      end

      # RBS parameters often have only a type, like (::string, ?int). Name those after the
      # type: string, int.
      def param_name(param)
        return param.name.to_s if param.name

        type = param.type
        type = type.type while type.is_a?(RBS::Types::Optional)
        return 'arg' unless type.respond_to?(:name)

        type.name.name.to_s.delete_prefix('_').gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
      end

      def documentation(comment)
        return nil if comment.nil?

        comment.string.sub(RDOC_HEADER, '').strip.presence
      end

      def readable(signature)
        signature.gsub(TOP_LEVEL_PREFIX, '')
      end
    end
  end
end
