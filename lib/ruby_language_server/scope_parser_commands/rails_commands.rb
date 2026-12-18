# frozen_string_literal: true

module RubyLanguageServer
  module ScopeParserCommands
    module RailsCommands
      # has_one :bar adds the methods bar and bar=.
      def rails_add_reference(node)
        name = command_arguments(node).first
        return if name.blank?

        line = command_line(node)
        column = command_column(node)
        [name, "#{name}="].each do |method_name|
          push_scope(RubyLanguageServer::ScopeData::Base::TYPE_METHOD, method_name, line, column, line)
          pop_scope
        end
      end

      alias on_has_one_command                 rails_add_reference
      alias on_has_many_command                rails_add_reference
      alias on_belongs_to_command              rails_add_reference
      alias on_has_and_belongs_to_many_command rails_add_reference
      alias on_scope_command                   rails_add_reference
      alias on_named_scope_command             rails_add_reference
      # alias on_ xxx _command rails_add_reference

      # A concern's included do ... end and prepended do ... end run in the class that
      # includes it, so what's defined in them (def, has_many, include, ...) is the
      # concern's.
      def on_included_command(_node)
        flatten_command_block if concern_body?
      end

      def on_prepended_command(_node)
        flatten_command_block if concern_body?
      end

      # class_methods do ... end defines the concern's ClassMethods module, as
      # ActiveSupport::Concern does, whose methods become the including class's class
      # methods (see Scope#ancestor_lookups).
      def on_class_methods_command(node)
        return unless concern_body? && flatten_command_block

        push_scope(ScopeData::Base::TYPE_MODULE, 'ClassMethods', command_line(node), command_column(node), command_end_line(node))
        @command_pushed_scope = true
      end

      private

      def concern_body?
        @current_scope&.class_type == ScopeData::Base::TYPE_MODULE
      end
    end
  end
end
