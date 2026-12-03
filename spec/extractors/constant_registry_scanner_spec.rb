# frozen_string_literal: true

require 'spec_helper'
require 'woods/extractors/constant_registry_scanner'

RSpec.describe Woods::Extractors::ConstantRegistryScanner do
  def candidates(body)
    described_class.call("module Catalog; class Registry; #{body}; end; end").filter_map { |record| record['name'] }
  end

  it 'pairs frozen symbol lists with the namespace receiving const_get and ignores other lists' do
    expect(candidates(<<~RUBY)).to contain_exactly('Catalog::Header', 'Catalog::PageFooter')
      ITEMS = %i[header page_footer].freeze
      COLORS = %i[red blue]
      def self.all
        ITEMS.map { |key| Catalog.const_get(key.to_s.camelize, false) }
      end
    RUBY
  end

  it 'reads an interpolated namespace and classify on word-list members' do
    expect(candidates(<<~'RUBY')).to contain_exactly('::Other::Header', '::Other::Footer')
      ITEMS = %w[headers footers]
      ITEMS.each { |key| "Other::#{key.classify}".safe_constantize }
    RUBY
  end

  it 'handles a named resolver with its single conventional list and explicit module parent' do
    expect(candidates(<<~RUBY)).to contain_exactly('::Catalog::Header')
      ITEMS = [:header]
      def self.fetch(key)
        module_parent.const_get(key.to_s.camelize)
      end
    RUBY
  end

  it 'follows only hash values on indexed access, including a literal key' do
    expect(candidates(<<~RUBY)).to contain_exactly('::Catalog::Header')
      HANDLERS = { welcome: 'Catalog::Header', done: 'Catalog::Footer' }
      HANDLERS[:welcome].constantize
    RUBY
    expect(candidates(<<~RUBY)).to contain_exactly('::Catalog::Header', '::Catalog::Footer')
      HANDLERS = { welcome: 'Catalog::Header', done: 'Catalog::Footer' }
      def self.dispatch(event)
        HANDLERS.fetch(event).constantize
      end
    RUBY
  end

  it 'follows numbered block parameters through a projection of registry values' do
    expect(candidates(<<~RUBY)).to contain_exactly('::Catalog::Footer')
      ITEMS = { done: 'Catalog::Footer' }
      ITEMS.values.map { _1.safe_constantize }
    RUBY
  end

  it 'follows the selected hash block parameter' do
    expect(candidates(<<~RUBY)).to contain_exactly('Catalog::Header', 'Catalog::Footer')
      HANDLERS = { welcome: :header, done: :footer }
      HANDLERS.each { |event, name| Catalog.const_get(name.to_s.camelize) }
    RUBY
  end

  it 'follows a collection guard and a local alias up to reassignment' do
    expect(candidates(<<~'RUBY')).to contain_exactly('::Catalog::Header')
      ITEMS = %w[header]
      def self.implementation(key)
        return unless ITEMS.include?(key)
        name = key.camelize
        "Catalog::#{name}".safe_constantize
        name = payload()
        "Wrong::#{name}".constantize
      end
    RUBY
  end

  it 'follows the guard only in its matching branch and distinguishes string from symbol hash keys' do
    expect(candidates(<<~RUBY)).to contain_exactly('Catalog::Header', '::Left')
      ITEMS = %w[header]
      MAP = { status: 'Left', 'status' => 'Right' }
      def self.implementation(key)
        if ITEMS.include?(key)
          Catalog.const_get(key.camelize)
        else
          Wrong.const_get(key.camelize)
        end
        MAP[:status].constantize
      end
    RUBY
  end

  it 'omits malformed input, computed collections and arbitrary Ruby in receiver or interpolation' do
    expect(described_class.call('module Catalog; const_get(')).to be_empty
    expect(candidates(<<~'RUBY')).to be_empty
      ITEMS = [:header, raise('do not run')]
      ITEMS.each { |name| Catalog.const_get(name.to_s.camelize) }
      SAFE = %w[header footer]
      SAFE.each { |name| dangerous_namespace.const_get(name.camelize) }
      SAFE.each { |name| "Catalog::#{raise(name)}".constantize }
      SAFE.each { |name| Other.each { |name| Catalog.const_get(name.camelize) } }
    RUBY
  end

  it 'keeps unrelated lookups and nested declarations separate from the collection owner' do
    expect(candidates(<<~RUBY)).to be_empty
      ITEMS = %w[header]
      def self.call(event)
        Catalog.const_get(event.camelize)
      end
      class Other
        ITEMS.each { |key| Catalog.const_get(key.camelize) }
      end
    RUBY
  end

  it 'marks handler-shaped declarations without looking up their superclass or generating callers' do
    records = described_class.call(<<~RUBY)
      module Webhooks
        class Received < BaseHandler; end
        class Parser; end
      end
      class InvoicePaid < EventHandler; end
      class Events::Handlers::Expired; end
    RUBY
    expect(records).to contain_exactly(*%w[Webhooks::Received InvoicePaid Events::Handlers::Expired].map do |owner|
      { 'owner' => owner, 'role' => 'handler' }
    end)
  end

  it 'does not emit constant_registry candidates from a literal collection cleared in the owner body' do
    expect(candidates(<<~RUBY)).to be_empty
      TYPES = %w[Stripe PayPal]
      TYPES.clear
      def self.load_all
        TYPES.each { |name| Object.const_get(name) }
      end
    RUBY
  end
end
