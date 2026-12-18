# frozen_string_literal: true

require_relative '../../../test_helper'
require 'minitest/autorun'

describe RubyLanguageServer::ScopeParserCommands::RailsCommands do
  before do
    @code_file_lines = <<-SOURCE
      class ModelClass
        has_one :something_else
      end
    SOURCE

    @parser = RubyLanguageServer::ScopeParser.new(@code_file_lines)
  end

  describe 'has_one' do
    it 'should have appropriate functions' do
      class_scope = @parser.root_scope.children.first
      assert_equal(['something_else', 'something_else='], class_scope.children.map(&:name))
    end
  end

  describe 'concerns' do
    let(:source) do
      <<~RUBY
        module Commentable
          extend ActiveSupport::Concern

          included do
            has_many :comments
            include Searchable
            local = 1

            def comment_count
            end
          end

          class_methods do
            def most_commented
            end
          end

          def self.not_inherited
          end
        end
      RUBY
    end

    before { RubyLanguageServer::ScopeParser.new(source) }

    def scope_at(path)
      RubyLanguageServer::ScopeData::Scope.find_by(path:)
    end

    it "makes what's defined in included do the module's" do
      assert_equal(%w[comments comments= comment_count], scope_at('Commentable').children.where(class_type: 'method', class_method: false).order(:top_line, :id).map(&:name))
      assert_equal(['Searchable'], scope_at('Commentable').included_modules)
      assert_includes(scope_at('Commentable').variables.map(&:name), 'local')
      assert_empty(RubyLanguageServer::ScopeData::Scope.where(class_type: 'block'))
    end

    it 'parses class_methods do as a ClassMethods module' do
      class_methods = scope_at('Commentable::ClassMethods')
      assert_equal('module', class_methods.class_type)
      assert_equal([['most_commented', false]], class_methods.children.map { |scope| [scope.name, scope.class_method] })
    end

    it 'leaves blocks with parameters, outside a module, or with a receiver alone' do
      RubyLanguageServer::ScopeParser.new(<<~RUBY)
        module WithParams
          included { |base| x = base }
        end
        class NotConcern
          class_methods do
            y = 1
          end
        end
        thing.included do
          z = 1
        end
      RUBY
      assert_equal(3, RubyLanguageServer::ScopeData::Scope.where(class_type: 'block').count)
      assert_nil(scope_at('NotConcern::ClassMethods'))
    end
  end
end
