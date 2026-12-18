# frozen_string_literal: true

require_relative '../../../test_helper'
require 'minitest/autorun'

describe RubyLanguageServer::ScopeParserCommands::RubyCommands do
  before do
    @code_file_lines = <<-SOURCE
      class ModelClass
        attr_reader :something_else, :something_else2
        attr :read_write
        attr_accessor :name, :age
        attr_writer :secret, :password

        # These are fcalls.  I'm not yet doing this.
        define_method(:add_one) { |arg| arg + 1 }
        define_method(:add_another, method(:add_one))
      end
    SOURCE

    @parser = RubyLanguageServer::ScopeParser.new(@code_file_lines)
  end

  let(:class_scope) { RubyLanguageServer::ScopeData::Scope.find_by_name('ModelClass') }

  describe 'attr_reader' do
    it 'should have appropriate functions' do
      method_names = class_scope.children.map(&:name)
      assert_includes method_names, 'something_else'
      assert_includes method_names, 'something_else2'
    end
  end

  describe 'attr' do
    it 'should have appropriate functions for read and write' do
      method_names = class_scope.children.map(&:name)
      assert_includes method_names, 'read_write'
      assert_includes method_names, 'read_write='
    end
  end

  describe 'attr_accessor' do
    it 'should create both reader and writer methods' do
      method_names = class_scope.children.map(&:name)

      # Should have both getter and setter for each attribute
      assert_includes method_names, 'name'
      assert_includes method_names, 'name='
      assert_includes method_names, 'age'
      assert_includes method_names, 'age='
    end
  end

  describe 'attr_writer' do
    it 'should create only writer methods' do
      method_names = class_scope.children.map(&:name)

      # Should only have setters, not getters
      assert_includes method_names, 'secret='
      assert_includes method_names, 'password='
      refute_includes method_names, 'secret'
      refute_includes method_names, 'password'
    end

    it 'gives the writer a value parameter' do
      writer = class_scope.children.find { |scope| scope.name == 'secret=' }
      assert_equal([{'name' => 'value', 'type' => 'required'}], writer.parsed_parameters)
    end
  end

  describe 'include and prepend' do
    def included_modules(source, path)
      RubyLanguageServer::ScopeParser.new(source)
      RubyLanguageServer::ScopeData::Scope.find_by(path:).included_modules
    end

    it 'records the modules a class includes and prepends, in order, as written' do
      source = <<~RUBY
        module App
          class Bar
            include Comparable, Helpers::Formatting
            prepend Logging
          end
        end
      RUBY
      assert_equal(%w[Comparable Helpers::Formatting Logging], included_modules(source, 'App::Bar'))
    end

    it 'records includes in a module' do
      assert_equal(['Other'], included_modules("module Mixin\n  include Other\nend\n", 'Mixin'))
    end

    it 'ignores include at the top level, in a method, or with a receiver' do
      source = <<~RUBY
        include TopLevel

        class Bar
          def baz
            include InMethod
          end
          list.include(Receiver)
          include :not_a_module
        end
      RUBY
      RubyLanguageServer::ScopeParser.new(source)
      assert_nil(RubyLanguageServer::ScopeData::Scope.find_by(path: 'Bar').included_modules)
      assert_empty(RubyLanguageServer::ScopeData::Scope.where.not(included_modules: nil))
    end
  end
end
