# frozen_string_literal: true

require 'spec_helper'
require 'woods/model_name_cache'

RSpec.describe Woods::ModelNameCache do
  after do
    described_class.reset!
  end

  describe '.model_names' do
    it 'returns descendant names when ActiveRecord::Base is defined' do
      user_class = double('User', name: 'User')
      post_class = double('Post', name: 'Post')
      stub_const('ActiveRecord::Base', double('AR::Base', descendants: [user_class, post_class]))

      expect(described_class.model_names).to eq(%w[User Post])
    end

    it 'returns empty array when ActiveRecord::Base is not defined' do
      # ActiveRecord::Base is not defined in the spec environment
      expect(described_class.model_names).to eq([])
    end

    # #215 / B-102. ApplicationRecord is an ActiveRecord::Base descendant and
    # its name appears in nearly every model file (`class User <
    # ApplicationRecord`), so including it in the scan regex wired a
    # :code_reference edge from almost every model to it — noise that inflated
    # its PageRank into ranks real hubs should hold.
    it 'excludes abstract models' do
      stub_const(
        'ActiveRecord::Base',
        double('AR::Base', descendants: [
                 double(name: 'ApplicationRecord', abstract_class?: true),
                 double(name: 'User', abstract_class?: false),
                 double(name: 'Post', abstract_class?: false)
               ])
      )

      expect(described_class.model_names).to eq(%w[User Post])
    end

    it 'keeps a descendant whose abstract_class? raises' do
      raising = double('Half::Loaded', name: 'HalfLoaded')
      allow(raising).to receive(:abstract_class?).and_raise(StandardError, 'not loaded')
      stub_const('ActiveRecord::Base', double('AR::Base', descendants: [raising]))

      # A phantom edge is a smaller error than a missing model.
      expect(described_class.model_names).to eq(['HalfLoaded'])
    end

    it 'keeps classes that do not respond to abstract_class? at all' do
      stub_const('ActiveRecord::Base', double('AR::Base', descendants: [double(name: 'User')]))

      expect(described_class.model_names).to eq(['User'])
    end

    it 'excludes auto-generated HABTM join models' do
      stub_const(
        'ActiveRecord::Base',
        double('AR::Base', descendants: [
                 double(name: 'Product'),
                 double(name: 'Product::HABTM_Categories'),
                 double(name: 'HABTM_Tags')
               ])
      )

      expect(described_class.model_names).to eq(['Product'])
    end

    it 'excludes stale pre-reload classes so removed names do not pollute names or short-name ambiguity' do
      old_ns = Module.new
      live_ns = Module.new
      stub_const('OldCacheNs', old_ns)
      stub_const('LiveCacheNs', live_ns)

      stale_book = Class.new
      old_ns.const_set(:Book, stale_book)
      old_ns.send(:remove_const, :Book)

      live_book = Class.new
      live_ns.const_set(:Book, live_book)

      stub_const('ActiveRecord::Base', double('AR::Base', descendants: [stale_book, live_book]))

      expect(described_class.model_names).to eq(['LiveCacheNs::Book'])
      expect(described_class.resolve_short_name('Book')).to eq('LiveCacheNs::Book')
    end
  end

  describe '.model_name_set' do
    before do
      stub_const('ActiveRecord::Base', double('AR::Base', descendants: [double('User', name: 'User'),
                                                                        double('Post', name: 'Post')]))
    end

    it 'answers the model names as a frozen set, the same object on every call' do
      set = described_class.model_name_set
      expect(set).to eq(Set['User', 'Post'])
      expect(set).to be_frozen
      expect(described_class.model_name_set).to equal(set)
    end

    it 'rebuilds the set after a reset' do
      set = described_class.model_name_set
      described_class.reset!
      expect(described_class.model_name_set).to eq(set)
      expect(described_class.model_name_set).not_to equal(set)
    end

    it 'follows a model name list that changes under it' do
      expect(described_class.model_name_set).to include('User')
      allow(described_class).to receive(:model_names).and_return(%w[Invoice])
      expect(described_class.model_name_set).to eq(Set['Invoice'])
    end
  end

  describe '.model_names_regex' do
    it 'matches model names as whole words' do
      stub_const('ActiveRecord::Base', double('AR::Base', descendants: [double(name: 'User')]))

      regex = described_class.model_names_regex
      expect('User').to match(regex)
      expect('UserService').not_to match(regex)
      expect('AdminUser').not_to match(regex)
    end

    it 'escapes names with regex-special characters' do
      stub_const('ActiveRecord::Base', double('AR::Base', descendants: [double(name: 'App::V2.User')]))

      regex = described_class.model_names_regex
      expect('App::V2.User').to match(regex)
      # The dot should be literal, not match any character
      expect('App::V2XUser').not_to match(regex)
    end

    it 'matches the longest name when one model name prefixes another' do
      # Alternation is ordered, not longest-match: with Library::Book first,
      # "Library::Book::Chapter" would match the shorter name (\b holds at
      # the ":"), producing a dependency edge to the wrong model.
      stub_const(
        'ActiveRecord::Base',
        double('AR::Base', descendants: [double(name: 'Library::Book'), double(name: 'Library::Book::Chapter')])
      )

      regex = described_class.model_names_regex
      expect('Library::Book::Chapter.create!(book: b)'[regex]).to eq('Library::Book::Chapter')
      expect('Library::Book.find(1)'[regex]).to eq('Library::Book')
    end
  end

  describe '.reset!' do
    it 'clears memoized values so next call recomputes' do
      ar_base = double('AR::Base')
      stub_const('ActiveRecord::Base', ar_base)

      allow(ar_base).to receive(:descendants).and_return([double(name: 'User')])
      expect(described_class.model_names).to eq(%w[User])

      described_class.reset!

      # After reset, descendants returns a different set — proves recomputation
      allow(ar_base).to receive(:descendants).and_return([double(name: 'Order'), double(name: 'Product')])
      expect(described_class.model_names).to eq(%w[Order Product])
    end
  end

  describe '.resolve_short_name' do
    it 'resolves a bare inner class name to its fully-qualified owner' do
      stub_const('ActiveRecord::Base',
                 double('AR::Base', descendants: [double(name: 'Library::Book')]))

      expect(described_class.resolve_short_name('Book')).to eq('Library::Book')
    end

    it 'returns nil for ambiguous short names (collision across namespaces)' do
      stub_const('ActiveRecord::Base',
                 double('AR::Base', descendants: [
                          double(name: 'Library::Book'),
                          double(name: 'Catalog::Book')
                        ]))

      expect(described_class.resolve_short_name('Book')).to be_nil
    end

    it 'returns a top-level name as itself' do
      stub_const('ActiveRecord::Base',
                 double('AR::Base', descendants: [double(name: 'User')]))

      expect(described_class.resolve_short_name('User')).to eq('User')
    end
  end

  describe '.short_names_regex' do
    it 'matches bare short names only when not preceded by :: or a word char' do
      stub_const('ActiveRecord::Base',
                 double('AR::Base', descendants: [double(name: 'Library::Book')]))

      regex = described_class.short_names_regex
      expect('Book.new').to match(regex)
      expect(' Book.new').to match(regex)
      # preceded by :: — already handled by the full-name regex, avoid double-count
      expect('Library::Book.new').not_to match(regex)
      # preceded by word char — part of another identifier, not our match
      expect('RareBook.new').not_to match(regex)
    end

    it 'does not include names with no namespace (they already match the full regex)' do
      stub_const('ActiveRecord::Base',
                 double('AR::Base', descendants: [double(name: 'User')]))

      # short name == full name, so nothing to add via short-names regex
      expect('User').not_to match(described_class.short_names_regex)
    end

    # False-positive guards — ghost edges from prose / string literals are
    # exactly what the tightened lookahead is meant to prevent.
    it 'does NOT match short names appearing in prose without a use-context' do
      stub_const('ActiveRecord::Base',
                 double('AR::Base', descendants: [double(name: 'Library::Book')]))

      regex = described_class.short_names_regex
      # YARD / freeform comment context ("- rewrite Book later")
      expect('rewrite Book later').not_to match(regex)
      # Bare string literal with no follow-up method call
      expect('"Book"').not_to match(regex)
    end

    it 'matches short names used as class references in common Ruby forms' do
      stub_const('ActiveRecord::Base',
                 double('AR::Base', descendants: [double(name: 'Library::Book')]))

      regex = described_class.short_names_regex
      expect('Book.new(isbn: "x")').to match(regex)
      expect('Book::INNER_CONST').to match(regex)
      expect('scope.push(Book)').to match(regex)
      expect('method_returns_book = Book').to match(regex)
    end
  end
end
