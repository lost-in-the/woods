# frozen_string_literal: true

require 'spec_helper'
require 'active_support/core_ext/module/introspection'
require 'fileutils'
require 'tmpdir'
require 'woods'
require 'woods/dependency_graph'
require 'woods/extracted_unit'
require 'woods/extractors/model_extractor'
require 'woods/extractors/superclass_dependency'
require 'woods/namespace_files'

RSpec.describe 'Abstract ActiveRecord base extraction and active namespace_files (WDS-265)' do
  include_context 'extractor setup'

  describe 'Woods::Extractors::ModelExtractor abstract_class support' do
    let(:extractor) { Woods::Extractors::ModelExtractor.new }

    before do
      stub_const('AbstractModelFixture', Module.new)
      stub_const('ActiveRecord::Base', Class.new do
        class << self
          attr_writer :abstract_class

          def descendants
            @descendants ||= []
          end

          def abstract_class?
            @abstract_class == true
          end

          def table_exists?
            raise 'abstract model should never query table_exists?' if abstract_class?

            false
          end

          def table_name
            raise 'abstract model should never query table_name' if abstract_class?

            nil
          end

          def primary_key
            raise 'abstract model should never query primary_key' if abstract_class?

            nil
          end

          def columns
            raise 'abstract model should never query columns' if abstract_class?

            []
          end

          def column_names
            []
          end

          def reflect_on_all_associations
            []
          end

          def _validators
            {}
          end

          def inheritance_column
            'type'
          end

          def descends_from_active_record?
            true
          end

          def defined_enums
            {}
          end

          def connects_to(**); end
        end
      end)
    end

    def declare(relative, source)
      path = create_file(relative, source)
      load path
      path
    end

    it 'discovers application-owned abstract_class? models under Rails.root while skipping gem-owned ones' do
      declare('app/models/abstract_model_fixture/application_record.rb', <<~RUBY)
        class AbstractModelFixture::ApplicationRecord < ActiveRecord::Base
          self.abstract_class = true
        end
      RUBY
      gem_abstract = Class.new(ActiveRecord::Base) do
        self.abstract_class = true
      end
      stub_const('AbstractModelFixture::GemRecord', gem_abstract)
      allow(ActiveRecord::Base).to receive(:descendants)
        .and_return([AbstractModelFixture::ApplicationRecord, AbstractModelFixture::GemRecord])

      expect(extractor.discoverable_classes).to eq([AbstractModelFixture::ApplicationRecord])
    end

    it 'skips stale removed abstract classes whose constant no longer resolves to the class object' do
      declare('app/models/abstract_model_fixture/stale_record.rb', <<~RUBY)
        class AbstractModelFixture::StaleRecord < ActiveRecord::Base
          self.abstract_class = true
        end
      RUBY
      stale = AbstractModelFixture::StaleRecord
      AbstractModelFixture.send(:remove_const, :StaleRecord)
      allow(ActiveRecord::Base).to receive(:descendants).and_return([stale])

      expect(extractor.discoverable_classes).to eq([])
    end

    it 'extracts an abstract model with metadata[:abstract_class] = true without table/column/index introspection' do
      declare('app/models/abstract_model_fixture/billing_record.rb', <<~RUBY)
        class AbstractModelFixture::BillingRecord < ActiveRecord::Base
          self.abstract_class = true
          connects_to database: { writing: :billing, reading: :billing_replica }
        end
      RUBY

      unit = extractor.extract_model(AbstractModelFixture::BillingRecord)

      expect(extractor.warnings).to eq([])
      expect(unit).not_to be_nil
      expect(unit.type).to eq(:model)
      expect(unit.identifier).to eq('AbstractModelFixture::BillingRecord')
      expect(unit.metadata[:abstract_class]).to be(true)
      expect(unit.metadata[:table_name]).to be_nil
      expect(unit.metadata[:primary_key]).to be_nil
      expect(unit.metadata[:table_exists]).to be(false)
      expect(unit.metadata[:columns]).to eq([])
      expect(unit.metadata[:column_count]).to eq(0)
      expect(unit.metadata[:is_sti_base]).to be(false)
      expect(unit.metadata[:is_sti_child]).to be(false)
      expect(unit.metadata[:database_roles]).to eq(writing: :billing, reading: :billing_replica)
    end

    it 'skips table-edge lookup for abstract AR bases even when table_name is set' do
      declare('app/models/abstract_model_fixture/legacy_base.rb', <<~RUBY)
        class AbstractModelFixture::LegacyBase < ActiveRecord::Base
          self.abstract_class = true
          def self.table_name = 'posts'
        end
      RUBY

      catalog = instance_double(Woods::Extractors::TableCatalog)
      allow(Woods::Extractors::TableCatalog).to receive(:from_runtime).and_return(catalog)
      allow(catalog).to receive(:for_model).and_return(double(identifier: 'table:posts'))

      unit = Woods::Extractors::ModelExtractor.new.extract_model(AbstractModelFixture::LegacyBase)
      expect(unit.metadata[:abstract_class]).to be(true)
      expect(unit.metadata[:table_name]).to be_nil
      expect(unit.dependencies.map { |d| d[:via] }).not_to include(:table)
    end

    it 'rejects an externally defined abstract AR base reopened at an app path' do
      outside = Dir.mktmpdir('woods-external-abstract')
      begin
        ext_file = File.join(outside, 'external_base.rb')
        File.write(ext_file, <<~RUBY)
          class AbstractModelFixture::ExternalBase < ActiveRecord::Base
            self.abstract_class = true
          end
        RUBY
        load ext_file
        declare('app/models/abstract_model_fixture/external_base.rb', <<~RUBY)
          class AbstractModelFixture::ExternalBase
            def helper_method; end
          end
        RUBY

        expect(Woods::Extractors::ModelExtractor.new.discoverable_classes)
          .not_to include(AbstractModelFixture::ExternalBase)
      ensure
        FileUtils.remove_entry(outside)
      end
    end

    it 'emits :inheritance edges from subclasses to application-owned abstract AR bases' do
      declare('app/models/abstract_model_fixture/application_record.rb', <<~RUBY)
        class AbstractModelFixture::ApplicationRecord < ActiveRecord::Base
          self.abstract_class = true
        end
      RUBY
      declare('app/models/abstract_model_fixture/ledger.rb', <<~RUBY)
        class AbstractModelFixture::Ledger < AbstractModelFixture::ApplicationRecord
        end
      RUBY

      dep = Woods::Extractors::SuperclassDependency.new.call(AbstractModelFixture::Ledger)
      expect(dep).to eq(type: :model, target: 'AbstractModelFixture::ApplicationRecord', via: :inheritance)
    end
  end

  describe Woods::NamespaceFiles do
    let(:graph) { Woods::DependencyGraph.new }

    before do
      unit = Woods::ExtractedUnit.new(
        type: :model,
        identifier: 'Catalog::Item',
        file_path: File.join(tmp_dir, 'app/models/catalog/item.rb')
      )
      unit.namespace = 'Catalog'
      graph.register(unit)
    end

    it 'maps namespace_only files strictly when they own an active Foo::* namespace' do
      create_file('app/models/catalog.rb', "module Catalog\nend\n")
      create_file('app/helpers/posts_helper.rb', "module PostsHelper\nend\n")
      create_file('app/models/catalog/item.rb', "module Catalog\n  class Item; end\nend\n")

      result = described_class.new(root: tmp_dir).build(graph)

      expect(result).to eq('Catalog' => 'app/models/catalog.rb')
      expect(result).not_to have_key('PostsHelper')
    end

    it 'omits files that already produced a unit in the dependency graph' do
      create_file('app/models/catalog.rb', "module Catalog\nend\n")
      root_unit = Woods::ExtractedUnit.new(
        type: :poro,
        identifier: 'Catalog',
        file_path: File.join(tmp_dir, 'app/models/catalog.rb')
      )
      graph.register(root_unit)

      expect(described_class.new(root: tmp_dir).build(graph)).to eq({})
    end

    it 'ignores symlinked namespace files escaping Rails.root' do
      outside = Dir.mktmpdir('woods-outside-ns')
      begin
        secret = File.join(outside, 'catalog.rb')
        File.write(secret, "module Catalog\nend\n")
        FileUtils.mkdir_p(File.join(tmp_dir, 'app/models'))
        File.symlink(secret, File.join(tmp_dir, 'app/models/catalog.rb'))

        expect(described_class.new(root: tmp_dir).build(graph)).to eq({})
      ensure
        FileUtils.remove_entry(outside)
      end
    end
  end
end
