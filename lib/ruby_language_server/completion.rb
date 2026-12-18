# frozen_string_literal: true

module RubyLanguageServer
  module Completion
    COMPLETION_ITEM_KIND = {
      text: 1,
      method: 2,
      function: 3,
      constructor: 4,
      field: 5,
      variable: 6,
      class: 7,
      interface: 8,
      module: 9,
      property: 10,
      unit: 11,
      value: 12,
      enum: 13,
      keyword: 14,
      snippet: 15,
      color: 16,
      file: 17,
      reference: 18
    }.freeze

    class << self
      # _context_scope is unused, and kept so callers don't change.
      def completion(context, _context_scope, position_scopes)
        RubyLanguageServer.logger.debug("completion(#{context}, #{position_scopes.map(&:name)})")
        completions =
          if context.length < 2
            scope_completions(context.first, position_scopes)
          else
            scope_completions_in_target_context(context, position_scopes)
          end
        # RubyLanguageServer.logger.debug("completions: #{completions.as_json}")
        {
          isIncomplete: true,
          items: completions.uniq.map do |word, hash|
            item = {
              label: word,
              kind: COMPLETION_ITEM_KIND[hash[:type]&.to_sym]
            }

            # Add snippet and parameter info for methods with parameters
            if hash[:type] == 'method' && hash[:parameters]&.any?
              item[:label] = generate_method_label(word, hash[:parameters])
              item[:insertText] = generate_method_snippet(word, hash[:parameters])
              item[:insertTextFormat] = 2 # Snippet format
              item[:detail] = format_parameter_details(hash[:parameters])
            end

            item
          end
        }
      end

      private

      def generate_method_label(method_name, parameters)
        return method_name if parameters.empty?

        param_labels = parameters.map do |param|
          case param['type']
          when 'keyword'
            "#{param['name'].delete_suffix(':')}:"
          when 'optional', 'optional_keyword'
            "[#{param['name']}]"
          else
            # rest, keyword_rest, block, and required params all use the name as-is
            param['name']
          end
        end

        "#{method_name}(#{param_labels.join(', ')})"
      end

      def format_parameter_details(parameters)
        return '' if parameters.empty?

        param_details = parameters.map do |param|
          case param['type']
          when 'keyword'
            "#{param['name'].delete_suffix(':')}: (keyword)"
          when 'optional'
            "#{param['name']} = #{param['default'] || '...'} (optional)"
          when 'optional_keyword'
            "#{param['name']} #{param['default'] || '...'} (optional)"
          when 'rest'
            "#{param['name']} (rest)"
          when 'keyword_rest'
            "#{param['name']} (keyword_rest)"
          when 'block'
            "#{param['name']} (block)"
          else
            "#{param['name']} (required)"
          end
        end

        param_details.join(', ')
      end

      def generate_method_snippet(method_name, parameters)
        return method_name if parameters.empty?

        # Build snippet with tab stops
        param_snippets = []
        tab_index = 1

        parameters.each do |param|
          next unless snippet_parameter?(param)

          param_snippets << case param['type']
                            when 'keyword'
                              # Keyword args with placeholder for value
                              # Remove trailing colon from param['name'] if present, then add it back
                              key_name = param['name'].delete_suffix(':')
                              "#{key_name}: ${#{tab_index}:value}"
                            else
                              # For all other types (rest, keyword_rest, block, required, optional)
                              # use the parameter name with a snippet placeholder
                              "${#{tab_index}:#{param['name']}}"
                            end
          tab_index += 1
        end

        "#{method_name}(#{param_snippets.join(', ')})"
      end

      # Optional keywords, ..., **nil and anonymous *, ** and & have nothing to fill in.
      def snippet_parameter?(param)
        return false if %w[optional_keyword forwarding no_keyword].include?(param['type'])

        !%w[* ** &].include?(param['name'])
      end

      def scopes_with_name(name, scopes)
        return scopes.where(name:) if scopes.respond_to?(:where)

        scopes.select { |scope| scope.name == name }
      end

      def scope_completions_in_target_context(context, scopes)
        context_word = context[-2]
        context_word = context_word.split('_').map(&:capitalize).join unless context_word.match?(/^[A-Z]/)
        context_scopes = RubyLanguageServer::ScopeData::Scope.where(name: context_word)
        RubyLanguageServer.logger.debug("context_scopes: #{context_scopes.to_json}")
        # scope_completions(context.last, Array(context_scopes) + scopes.includes(:variables))
        (scope_completions(context.last, Array(context_scopes), class_methods: true).to_a + scope_completions(context.last, scopes.includes(:variables)).to_a).uniq.to_h
      end

      def module_completions(word)
        class_and_module_types = [RubyLanguageServer::ScopeData::Base::TYPE_CLASS, RubyLanguageServer::ScopeData::Base::TYPE_MODULE]

        # The closest from each source, so core and gem names can't crowd out the project's.
        candidates = RubyLanguageServer::ScopeData::Scope.where(class_type: class_and_module_types)
        words = %i[from_project from_gems from_core].flat_map { |source| candidates.public_send(source).closest_to(word).limit(20).to_a }
        words = words.uniq(&:name)
        RubyLanguageServer.logger.debug { "module_completions: #{words.as_json}" }
        # words.to_a.sort_by(&:depth).each_with_object({}){|a_word, hash| hash[a_word.name] = {depth: a_word.depth, type: a_word.class_type} }
        good_words = FuzzyMatch.new(words.to_a, read: :name, threshold: 0.01).find_all(word).slice(0..10) || []
        good_words.to_h { |w| [w.name, {depth: w.depth, type: w.class_type}] }
      end

      # class_methods: also offer the class methods that included modules' ClassMethods
      # give (after Foo.).
      # Members inherited from superclasses and included modules are candidates too, and
      # with class_methods, those of included modules' ClassMethods.
      def inherited_scope_ids(scopes, class_methods:)
        ancestors = scopes.select(&:class_or_module_scope?).flat_map(&:ancestor_scopes).uniq
        ids = ancestors.map(&:id)
        ids += RubyLanguageServer::ScopeData::Scope.class_methods_scopes_for(ancestors.select(&:module_scope?)).values.flatten.map(&:id) if class_methods
        ids
      end

      def scope_completions(word, scopes, class_methods: false)
        return module_completions(word) if word.match?(/\A[A-Z][a-z]/)

        scope_ids = scopes.map(&:id)
        inherited_ids = inherited_scope_ids(scopes, class_methods:)
        word_scopes = scopes.to_a + RubyLanguageServer::ScopeData::Scope.where(parent_id: scope_ids).closest_to(word).limit(5)
        word_scopes += RubyLanguageServer::ScopeData::Scope.where(parent_id: inherited_ids).closest_to(word).limit(5) if inherited_ids.any?
        scope_words = word_scopes.select(&:named_scope?).sort_by(&:depth).map { |scope| [scope.name, scope] }
        variable_words = RubyLanguageServer::ScopeData::Variable.where(scope_id: scope_ids).closest_to(word).limit(5).map { |variable| [variable.name, variable.scope] }
        words = (scope_words + variable_words).to_h
        good_words = FuzzyMatch.new(words.keys, threshold: 0.01).find_all(word).slice(0..10) || []
        good_words.each_with_object({}) do |w, hash|
          scope = words[w]
          hash[w] = {depth: scope.depth, type: scope.class_type}
          # Include parameters for methods
          hash[w][:parameters] = scope.parsed_parameters if scope.method? && scope.parameters.present?
        end
      end
    end
  end
end
