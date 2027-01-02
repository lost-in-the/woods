# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'fileutils'
require 'timeout'
require 'active_support/core_ext/object/blank'
require 'woods/model_name_cache'
require 'woods/extractors/caching_extractor'
require 'woods/extractor'

RSpec.describe Woods::Extractors::CachingExtractor do
  include_context 'extractor setup'

  # ── Initialization ───────────────────────────────────────────────────

  describe '#initialize' do
    it 'returns empty array when no files have cache calls' do
      extractor = described_class.new
      expect(extractor.extract_all).to eq([])
    end
  end

  # ── extract_all ──────────────────────────────────────────────────────

  describe '#extract_all' do
    it 'discovers caching in controller files' do
      create_file('app/controllers/products_controller.rb', <<~RUBY)
        class ProductsController < ApplicationController
          def show
            @product = Rails.cache.fetch("product/\#{params[:id]}") do
              Product.find(params[:id])
            end
          end
        end
      RUBY

      units = described_class.new.extract_all
      expect(units.size).to eq(1)
      expect(units.first.type).to eq(:caching)
    end

    it 'discovers caching in model files' do
      create_file('app/models/product.rb', <<~RUBY)
        class Product < ApplicationRecord
          def cached_price
            Rails.cache.fetch("product_price/\#{id}") { price }
          end
        end
      RUBY

      units = described_class.new.extract_all
      expect(units.size).to eq(1)
      expect(units.first.metadata[:file_type]).to eq(:model)
    end

    it 'discovers caching in view erb files' do
      create_file('app/views/products/index.html.erb', <<~ERB)
        <% cache @products do %>
          <%= render @products %>
        <% end %>
      ERB

      units = described_class.new.extract_all
      expect(units.size).to eq(1)
      expect(units.first.metadata[:file_type]).to eq(:view)
    end

    it 'discovers fragment caching in view haml files' do
      create_file('app/views/widgets/index.html.haml', <<~HAML)
        - cache @widgets do
          = render @widgets
      HAML

      units = described_class.new.extract_all
      expect(units.map(&:identifier)).to eq(['app/views/widgets/index.html.haml'])
      expect(units.first.metadata[:file_type]).to eq(:view)
      expect(units.first.metadata[:cache_strategy]).to eq(:fragment)
    end

    it 'discovers jbuilder cache! blocks in view jbuilder files' do
      create_file('app/views/ledgers/show.json.jbuilder', <<~JBUILDER)
        json.cache! ['v1', @ledger], expires_in: 10.minutes do
          json.extract! @ledger, :id, :balance
        end
      JBUILDER

      units = described_class.new.extract_all
      expect(units.map(&:identifier)).to eq(['app/views/ledgers/show.json.jbuilder'])
      expect(units.first.metadata[:cache_strategy]).to eq(:fragment)
    end

    it 'does not scan slim views, which have no template engine' do
      create_file('app/views/widgets/index.html.slim', "- cache @widgets do\n  = render @widgets\n")

      expect(described_class.new.extract_all).to eq([])
    end

    it 'skips files with no cache calls' do
      create_file('app/controllers/products_controller.rb', <<~RUBY)
        class ProductsController < ApplicationController
          def index
            @products = Product.all
          end
        end
      RUBY

      units = described_class.new.extract_all
      expect(units).to eq([])
    end

    it 'discovers multiple files with caching' do
      create_file('app/controllers/products_controller.rb', <<~RUBY)
        class ProductsController
          def show
            Rails.cache.fetch("p/\#{params[:id]}") { Product.find(params[:id]) }
          end
        end
      RUBY

      create_file('app/models/user.rb', <<~RUBY)
        class User
          def stats
            Rails.cache.read("user_stats/\#{id}")
          end
        end
      RUBY

      units = described_class.new.extract_all
      expect(units.size).to eq(2)
    end
  end

  # ── extract_caching_file ─────────────────────────────────────────────

  describe '#extract_caching_file' do
    it 'extracts a file with Rails.cache.fetch' do
      path = create_file('app/controllers/products_controller.rb', <<~RUBY)
        class ProductsController
          def show
            Rails.cache.fetch("product/1") { Product.find(1) }
          end
        end
      RUBY

      unit = described_class.new.extract_caching_file(path, :controller)
      expect(unit).not_to be_nil
      expect(unit.type).to eq(:caching)
      expect(unit.file_path).to eq(path)
    end

    it 'returns nil for files with no cache calls' do
      path = create_file('app/controllers/products_controller.rb', <<~RUBY)
        class ProductsController
          def index
            @products = Product.all
          end
        end
      RUBY

      unit = described_class.new.extract_caching_file(path, :controller)
      expect(unit).to be_nil
    end

    it 'returns nil for non-existent files' do
      unit = described_class.new.extract_caching_file('/nonexistent/path.rb', :controller)
      expect(unit).to be_nil
    end

    it 'sets identifier to the relative path' do
      path = create_file('app/controllers/products_controller.rb', <<~RUBY)
        class ProductsController
          def show
            Rails.cache.fetch("p") { 1 }
          end
        end
      RUBY

      unit = described_class.new.extract_caching_file(path, :controller)
      expect(unit.identifier).to eq('app/controllers/products_controller.rb')
    end

    it 'sets source_code with annotation header' do
      path = create_file('app/controllers/products_controller.rb', <<~RUBY)
        class ProductsController
          def show
            Rails.cache.fetch("p") { 1 }
          end
        end
      RUBY

      unit = described_class.new.extract_caching_file(path, :controller)
      expect(unit.source_code).to include('# ║ Caching:')
      expect(unit.source_code).to include('Rails.cache.fetch')
    end

    it 'sets namespace to nil' do
      path = create_file('app/models/user.rb', <<~RUBY)
        class User
          def stats; Rails.cache.read("k"); end
        end
      RUBY

      unit = described_class.new.extract_caching_file(path, :model)
      expect(unit.namespace).to be_nil
    end

    it 'all dependencies have :via key' do
      path = create_file('app/controllers/orders_controller.rb', <<~RUBY)
        class OrdersController
          def show
            Rails.cache.fetch("order/1") { OrderService.find(1) }
          end
        end
      RUBY

      unit = described_class.new.extract_caching_file(path, :controller)
      unit.dependencies.each do |dep|
        expect(dep).to have_key(:via), "Dependency #{dep.inspect} missing :via key"
      end
    end

    it 'infers file_type from path when not passed' do
      path = create_file('app/controllers/products_controller.rb', <<~RUBY)
        class ProductsController
          def show
            Rails.cache.fetch("p") { 1 }
          end
        end
      RUBY

      unit = described_class.new.extract_caching_file(path)
      expect(unit.metadata[:file_type]).to eq(:controller)
    end
  end

  # ── Metadata ─────────────────────────────────────────────────────────

  describe 'metadata' do
    it 'detects Rails.cache.fetch as low_level strategy' do
      path = create_file('app/controllers/products_controller.rb', <<~RUBY)
        class ProductsController
          def show
            Rails.cache.fetch("key") { compute }
          end
        end
      RUBY

      unit = described_class.new.extract_caching_file(path, :controller)
      expect(unit.metadata[:cache_strategy]).to eq(:low_level)
    end

    it 'detects caches_action as action strategy' do
      path = create_file('app/controllers/products_controller.rb', <<~RUBY)
        class ProductsController < ActionController::Base
          caches_action :show
        end
      RUBY

      unit = described_class.new.extract_caching_file(path, :controller)
      expect(unit.metadata[:cache_strategy]).to eq(:action)
    end

    it 'detects cache do block as fragment strategy' do
      path = create_file('app/views/products/show.html.erb', <<~ERB)
        <% cache @product do %>
          <%= @product.name %>
        <% end %>
      ERB

      unit = described_class.new.extract_caching_file(path, :view)
      expect(unit.metadata[:cache_strategy]).to eq(:fragment)
    end

    it 'detects mixed strategy when multiple types present' do
      path = create_file('app/controllers/products_controller.rb', <<~RUBY)
        class ProductsController < ActionController::Base
          caches_action :show

          def index
            Rails.cache.fetch("products") { Product.all }
          end
        end
      RUBY

      unit = described_class.new.extract_caching_file(path, :controller)
      expect(unit.metadata[:cache_strategy]).to eq(:mixed)
    end

    it 'populates cache_calls array' do
      path = create_file('app/controllers/products_controller.rb', <<~RUBY)
        class ProductsController
          def show
            Rails.cache.fetch("p") { 1 }
            Rails.cache.write("q", 2)
          end
        end
      RUBY

      unit = described_class.new.extract_caching_file(path, :controller)
      expect(unit.metadata[:cache_calls]).to be_an(Array)
      expect(unit.metadata[:cache_calls].size).to be >= 2
    end

    it 'includes cache call types in cache_calls' do
      path = create_file('app/models/user.rb', <<~RUBY)
        class User
          def cached_data
            Rails.cache.fetch("user/1") { load_data }
          end
        end
      RUBY

      unit = described_class.new.extract_caching_file(path, :model)
      fetch_call = unit.metadata[:cache_calls].find { |c| c[:type] == :fetch }
      expect(fetch_call).not_to be_nil
    end

    it 'extracts TTL from expires_in option' do
      path = create_file('app/models/user.rb', <<~RUBY)
        class User
          def cached_data
            Rails.cache.fetch("user/1", expires_in: 1.hour) { load_data }
          end
        end
      RUBY

      unit = described_class.new.extract_caching_file(path, :model)
      fetch_call = unit.metadata[:cache_calls].find { |c| c[:type] == :fetch }
      expect(fetch_call[:ttl]).to include('1.hour')
    end

    # #201 — key/TTL parsing ran against the whole source, so every entry got
    # the first call's key and the first expires_in in the file.
    it 'attributes keys and TTLs to each call individually' do
      path = create_file('app/models/report.rb', <<~RUBY)
        class Report
          def hourly
            Rails.cache.fetch("report/hourly", expires_in: 1.hour) { compute_hourly }
          end

          def daily
            Rails.cache.fetch("report/daily", expires_in: 12.hours) { compute_daily }
          end
        end
      RUBY

      unit = described_class.new.extract_caching_file(path, :model)
      fetch_calls = unit.metadata[:cache_calls].select { |c| c[:type] == :fetch }

      expect(fetch_calls.size).to eq(2)
      expect(fetch_calls).to contain_exactly(
        { type: :fetch, key_pattern: '"report/hourly"', ttl: '1.hour', options: { expires_in: '1.hour' } },
        { type: :fetch, key_pattern: '"report/daily"', ttl: '12.hours', options: { expires_in: '12.hours' } }
      )
    end

    it 'does not give a call without expires_in a neighboring call TTL' do
      path = create_file('app/models/report.rb', <<~RUBY)
        class Report
          def cached
            Rails.cache.fetch("report/cached", expires_in: 1.hour) { compute }
          end

          def latest
            Rails.cache.read("report/latest")
          end
        end
      RUBY

      unit = described_class.new.extract_caching_file(path, :model)
      read_call = unit.metadata[:cache_calls].find { |c| c[:type] == :read }

      expect(read_call[:key_pattern]).to eq('"report/latest"')
      expect(read_call[:ttl]).to be_nil
    end

    it 'sets file_type correctly' do
      path = create_file('app/models/product.rb', <<~RUBY)
        class Product
          def price_key; Rails.cache.fetch("k") { 1 }; end
        end
      RUBY

      unit = described_class.new.extract_caching_file(path, :model)
      expect(unit.metadata[:file_type]).to eq(:model)
    end

    it 'includes loc count' do
      path = create_file('app/controllers/products_controller.rb', <<~RUBY)
        class ProductsController
          def show
            Rails.cache.fetch("p") { 1 }
          end
        end
      RUBY

      unit = described_class.new.extract_caching_file(path, :controller)
      expect(unit.metadata[:loc]).to be_a(Integer)
      expect(unit.metadata[:loc]).to be > 0
    end

    it 'includes all expected metadata keys' do
      path = create_file('app/controllers/products_controller.rb', <<~RUBY)
        class ProductsController
          def show; Rails.cache.fetch("p") { 1 }; end
        end
      RUBY

      unit = described_class.new.extract_caching_file(path, :controller)
      meta = unit.metadata

      expect(meta).to have_key(:cache_calls)
      expect(meta).to have_key(:cache_strategy)
      expect(meta).to have_key(:file_type)
      expect(meta).to have_key(:loc)
    end

    it 'detects cache_key pattern' do
      path = create_file('app/models/product.rb', <<~RUBY)
        class Product
          def cache_key
            "product/\#{id}/\#{updated_at}"
          end
        end
      RUBY

      unit = described_class.new.extract_caching_file(path, :model)
      expect(unit).not_to be_nil
      cache_key_call = unit.metadata[:cache_calls].find { |c| c[:type] == :cache_key }
      expect(cache_key_call).not_to be_nil
    end

    it 'counts cache_key and cache_key_with_version called on a receiver' do
      path = create_file('app/models/ledger.rb', <<~RUBY)
        class Ledger
          def digest_key = "\#{owner.cache_key}/\#{entries.cache_key_with_version}"
          def stamp = account&.cache_version
        end
      RUBY

      types = described_class.new.extract_caching_file(path, :model).metadata[:cache_calls].map { |c| c[:type] }
      expect(types).to eq(%i[cache_key cache_key cache_version])
    end

    {
      'jbuilder' => ['app/views/widgets/show.json.jbuilder', "json.cache! cache_key do\n  json.id 1\nend\n"],
      'erb' => ['app/views/widgets/show.html.erb', "<% cache cache_key do %>\n  <p>hi</p>\n<% end %>\n"],
      'haml' => ['app/views/widgets/show.html.haml', "- cache cache_version do\n  %p hi\n"]
    }.each do |engine, (relative, source)|
      it "does not count a bare cache_key/cache_version argument in a #{engine} view as a call" do
        path = create_file(relative, source)

        calls = described_class.new.extract_caching_file(path, :view).metadata[:cache_calls]
        expect(calls.map { |c| c[:type] }).to eq([:fragment])
      end
    end

    it 'keeps an implicit-self cache_key call as the only cache signal of a model' do
      path = create_file('app/models/ledger.rb', <<~'RUBY')
        class Ledger
          def archive_path
            "archives/#{cache_key}/#{cache_key_with_version}/#{cache_version}.csv"
          end
        end
      RUBY

      unit = described_class.new.extract_caching_file(path, :model)
      expect(unit.metadata[:cache_calls].map { |c| c[:type] }).to eq(%i[cache_key cache_key cache_version])
    end

    it 'does not count a bare cache_key argument nested in a cache key or a Rails.cache call' do
      path = create_file('app/models/ledger.rb', <<~RUBY)
        class Ledger
          def totals = Rails.cache.fetch(cache_key) { compute }
          def summary = Rails.cache.read([cache_key_with_version, "summary"])
        end
      RUBY

      types = described_class.new.extract_caching_file(path, :model).metadata[:cache_calls].map { |c| c[:type] }
      expect(types).to eq(%i[fetch read])
    end

    # An argument range in different units from the match offsets ends short
    # of (or runs past) a multibyte key's arguments, miscounting the bare key
    # inside them or the implicit-self call in the block.
    it 'measures argument ranges in the units of the match offsets, after a multibyte key' do
      path = create_file('app/views/widgets/show.html.erb',
                         "<% cache ['☃☃☃☃☃☃', cache_key] do %><%= cache_key %>\n<% end %>\n")

      calls = described_class.new.extract_caching_file(path, :view).metadata[:cache_calls]
      expect(calls.map { |c| c[:type] }).to eq(%i[fragment cache_key])
    end

    it 'still counts a receiver cache_key call inside cache call arguments' do
      path = create_file('app/views/ledgers/show.json.jbuilder', <<~JBUILDER)
        json.cache! [ledger.cache_key, cache_key], expires_in: 1.hour do
          json.id ledger.id
        end
      JBUILDER

      types = described_class.new.extract_caching_file(path, :view).metadata[:cache_calls].map { |c| c[:type] }
      expect(types).to eq(%i[fragment cache_key])
    end
  end

  # ── Cache call arguments ─────────────────────────────────────────────

  # key_pattern is the call's own key expression (source text); options holds
  # the literal-valued cache options. ttl keeps any expires_in expression.
  describe 'cache call arguments' do
    def calls_for(relative, source)
      described_class.new.extract_caching_file(create_file(relative, source)).metadata[:cache_calls]
    end

    it 'reuses the first Prism recovery tree when a trailing end prevents a clean parse' do
      snippet = 'Rails.cache.read(:item); end'
      allow(Prism).to receive(:parse).and_call_original
      result = Woods::Extractors::CacheCallArguments.read(snippet, 0)

      expect(result[:key_pattern]).to eq(':item')
      expect(Prism).to have_received(:parse).with(snippet).once
    end

    it 'captures the key of a haml fragment cache' do
      calls = calls_for('app/views/shipments/show.html.haml', <<~HAML)
        - cache [shipment.label_images_cache_key, "images"] do
          = render shipment.labels
      HAML

      expect(calls).to eq([{ type: :fragment, key_pattern: '[shipment.label_images_cache_key, "images"]',
                             ttl: nil, options: {} }])
    end

    it 'captures the key and literal options of a jbuilder cache! block' do
      calls = calls_for('app/views/widgets/show.json.jbuilder', <<~JBUILDER)
        json.cache! [widget, 'v2'], expires_in: 1.hour do
          json.id widget.id
        end
      JBUILDER

      expect(calls).to eq([{ type: :fragment, key_pattern: "[widget, 'v2']", ttl: '1.hour',
                             options: { expires_in: '1.hour' } }])
    end

    it 'captures the key and literal options of an erb fragment cache' do
      calls = calls_for('app/views/widgets/index.html.erb', <<~ERB)
        <% cache [@widgets, 'v3'], expires_in: 10.minutes, race_condition_ttl: 30.seconds, if: :fresh? do -%>
          <%= render @widgets %>
        <% end %>
      ERB

      expect(calls).to eq([{ type: :fragment, key_pattern: "[@widgets, 'v3']", ttl: '10.minutes',
                             options: { expires_in: '10.minutes', race_condition_ttl: '30.seconds', if: ':fresh?' } }])
    end

    it 'keeps a computed expires_in as ttl but leaves non-literal options out' do
      calls = calls_for('app/views/widgets/show.html.erb', <<~ERB)
        <% cache @widget, expires_in: ttl_for(@widget), unless: current_user.admin? do %>
          <p>hi</p>
        <% end %>
      ERB

      expect(calls).to eq([{ type: :fragment, key_pattern: '@widget', ttl: 'ttl_for(@widget)', options: {} }])
    end

    it 'takes the key after the condition for conditional fragment caches' do
      erb = calls_for('app/views/widgets/index.html.erb', "<% cache_if feature_on?, [@widget] do %>\n<% end %>\n")
      jbuilder = calls_for('app/views/widgets/show.json.jbuilder', <<~JBUILDER)
        json.cache_if! admin?, [widget, 'admin'], expires_in: 5.minutes do
          json.id widget.id
        end
      JBUILDER

      expect(erb).to eq([{ type: :fragment, key_pattern: '[@widget]', ttl: nil, options: {} }])
      expect(jbuilder).to eq([{ type: :fragment, key_pattern: "[widget, 'admin']", ttl: '5.minutes',
                                options: { expires_in: '5.minutes' } }])
    end

    it 'keeps interpolation and brackets inside a Rails.cache key whole' do
      calls = calls_for('app/models/ledger.rb', <<~'RUBY')
        class Ledger
          def balance
            Rails.cache.fetch("ledger/#{params[:id]}/balance", expires_in: 5.minutes) { compute }
          end
        end
      RUBY

      expect(calls).to eq([{ type: :fetch, key_pattern: "\"ledger/\#{params[:id]}/balance\"", ttl: '5.minutes',
                             options: { expires_in: '5.minutes' } }])
    end

    it 'reads arguments that span several lines' do
      calls = calls_for('app/models/ledger.rb', <<~RUBY)
        class Ledger
          def totals
            Rails.cache.fetch(
              ["ledger", id, "totals"],
              expires_in: 1.day,
              race_condition_ttl: 10
            ) { compute }
          end
        end
      RUBY

      expect(calls).to eq([{ type: :fetch, key_pattern: '["ledger", id, "totals"]', ttl: '1.day',
                             options: { expires_in: '1.day', race_condition_ttl: '10' } }])
    end

    it 'reads a call that shares its line with the rest of a one-line method' do
      calls = calls_for('app/models/ledger.rb', <<~RUBY)
        class Ledger
          def balance; Rails.cache.fetch("ledger/balance", expires_in: 1.hour) { compute }; end
        end
      RUBY

      expect(calls).to eq([{ type: :fetch, key_pattern: '"ledger/balance"', ttl: '1.hour',
                             options: { expires_in: '1.hour' } }])
    end

    it 'reads a store call written without parentheses' do
      calls = calls_for('app/models/ledger.rb', <<~RUBY)
        class Ledger
          def balance
            Rails.cache.fetch "ledger/balance", expires_in: 1.hour do
              compute
            end
          end

          def stale? = Rails.cache.exist? :ledger_stale

          def forget = Rails.cache.delete [id, "totals"]
        end
      RUBY

      expect(calls).to eq([
                            { type: :fetch, key_pattern: '"ledger/balance"', ttl: '1.hour',
                              options: { expires_in: '1.hour' } },
                            { type: :delete, key_pattern: '[id, "totals"]', ttl: nil, options: {} },
                            { type: :exist, key_pattern: ':ledger_stale', ttl: nil, options: {} }
                          ])
    end

    it 'keeps a key whose string mentions cache as one fragment call' do
      erb = calls_for('app/views/widgets/show.html.erb', <<~ERB)
        <% cache [@widget, "cache me now"] do %>
        <% end %>
      ERB
      haml = calls_for('app/views/widgets/show.html.haml', <<~'HAML')
        - cache [@widget, 'cache it', "say \"cache me\""] do
          %p hi
      HAML

      expect(erb).to eq([{ type: :fragment, key_pattern: '[@widget, "cache me now"]', ttl: nil, options: {} }])
      expect(haml).to eq([{ type: :fragment, key_pattern: %q([@widget, 'cache it', "say \\"cache me\\""]), ttl: nil,
                            options: {} }])
    end

    it 'does not read a fragment cache out of another cache call arguments' do
      calls = calls_for('app/models/ledger.rb', <<~RUBY)
        class Ledger
          def notes = Rails.cache.fetch([id, "cache me do"]) { compute }
        end
      RUBY

      expect(calls.map { |c| c[:type] }).to eq([:fetch])
    end

    {
      'output tag in an attribute with a fallback' => '<i data-token="<%= Rails.cache.read(KEY) || fallback %>"></i>',
      'ternary' => '<i data-token="<%= Rails.cache.read(KEY) ? token : nil %>"></i>',
      'chained call' => '<i data-token="<%= Rails.cache.read(KEY).to_s %>"></i>',
      'safe navigation' => '<i data-token="<%= Rails.cache.read(KEY)&.token %>"></i>',
      'elsif condition' => "<% if a %>\n<% elsif Rails.cache.read(KEY).present? %>\n<% end %>",
      'compound condition' => "<% if Rails.cache.read(KEY) && ready? %>\n<% end %>",
      'chained block' => '<%= Rails.cache.fetch(KEY) { 1 }.to_s %>'
    }.each do |shape, template|
      it "reads the key of a call inside a larger expression: #{shape}" do
        key = "\"widget-token-\#{current_owner.id}\""
        calls = calls_for('app/views/widgets/show.html.erb', "#{template.sub('KEY', key)}\n")

        expect(calls.map { |c| c[:key_pattern] }).to eq([key])
      end
    end

    it 'truncates a long key expression to 120 characters' do
      key = "[#{Array.new(40) { |i| "part_#{i}" }.join(', ')}]"
      calls = calls_for('app/views/widgets/index.html.haml', "- cache #{key} do\n  %p hi\n")

      expect(calls.first[:key_pattern]).to eq(key[0, 120])
    end
  end

  # ── Source encoding ──────────────────────────────────────────────────

  # Under a POSIX locale a bare File.read tags source as US-ASCII, and a
  # multibyte template then fails the byte-offset scan.
  describe 'source encoding' do
    it 'scrubs bytes that are not valid UTF-8 and still extracts the cache calls' do
      path = create_file('app/views/widgets/index.html.haml',
                         "-# caf\xE9 note\n- cache [@widget] do\n  %p= Rails.cache.read(\"widget/key\")\n".b)

      unit = with_posix_default_external { described_class.new.extract_caching_file(path) }

      expect(unit).not_to be_nil
      expect(unit.metadata[:cache_calls].map { |c| c[:key_pattern] }).to eq(['"widget/key"', '[@widget]'])
      expect(unit.source_code).to include("caf\uFFFD")
    end

    it 'reads a multibyte source the same under a POSIX default external encoding' do
      path = create_file('app/views/widgets/show.html.haml', <<~HAML)
        -# Ünïcødé ☃ comment
        - cache [@widget, "☃"] do
          %p= Rails.cache.read("widget/☃")
      HAML

      unit = with_posix_default_external { described_class.new.extract_caching_file(path) }
      calls = unit&.metadata&.fetch(:cache_calls)

      expect(calls&.map { |c| c[:key_pattern] }).to eq(['"widget/☃"', '[@widget, "☃"]'])
    end
  end

  # ── Custom cache stores ──────────────────────────────────────────────

  # A store a file obtains itself (from `.cache_store`,
  # `ActiveSupport::Cache.lookup_store`, or `ActiveSupport::Cache::*Store.new`)
  # is a cache like Rails.cache; its calls carry the receiver as :store.
  describe 'custom cache stores' do
    def extract(source)
      described_class.new.extract_caching_file(create_file('app/models/widget.rb', source))
    end

    it 'records calls on a local assigned from cache_store' do
      unit = extract(<<~'RUBY')
        class Widget
          def sync
            store = WidgetConnection.cache_store
            store.write("widget/#{id}", payload, expires_in: 10.minutes)
            store.fetch("widget/#{id}")
          end
        end
      RUBY

      key = "\"widget/\#{id}\""
      origin = 'WidgetConnection.cache_store'
      write = { type: :write, key_pattern: key, ttl: '10.minutes', options: { expires_in: '10.minutes' },
                store: 'store', store_origin: origin }
      fetch = { type: :fetch, key_pattern: key, ttl: nil, options: {}, store: 'store', store_origin: origin }
      expect(unit.metadata[:cache_calls]).to eq([write, fetch])
      expect(unit.metadata[:cache_strategy]).to eq(:low_level)
    end

    it 'records calls on a constant assigned from lookup_store' do
      unit = extract(<<~'RUBY')
        class Ledger
          LEDGER_CACHE = ActiveSupport::Cache.lookup_store(:memory_store)
          def balance = LEDGER_CACHE.read("ledger/#{id}")
          def reset = LEDGER_CACHE.delete("ledger/#{id}")
          def cached? = LEDGER_CACHE.exist?("ledger/#{id}")
        end
      RUBY

      calls = unit.metadata[:cache_calls]
      expect(calls.map { |c| c[:type] }).to eq(%i[read delete exist])
      expect(calls.map { |c| c[:store] }.uniq).to eq(['LEDGER_CACHE'])
      expect(calls.map { |c| c[:store_origin] }.uniq).to eq(['ActiveSupport::Cache.lookup_store(:memory_store)'])
    end

    it 'records calls on a memoizing method and its ivar' do
      unit = extract(<<~'RUBY')
        class Shipment
          def label_cache
            @label_cache ||= ActiveSupport::Cache::MemoryStore.new(size: 1.megabyte)
          end

          def label = label_cache.fetch("shipment/#{id}/label", expires_in: 1.hour) { render_label }
          def clear = @label_cache.delete("shipment/#{id}/label")
        end
      RUBY

      calls = unit.metadata[:cache_calls]
      expect(calls.map { |c| [c[:type], c[:store], c[:ttl]] }).to eq([[:fetch, 'label_cache', '1.hour'],
                                                                      [:delete, '@label_cache', nil]])
      expect(calls.map { |c| c[:store_origin] }.uniq).to eq(['ActiveSupport::Cache::MemoryStore.new(size: 1.megabyte)'])
    end

    it 'records a call chained straight onto the store expression' do
      calls = extract("WidgetConnection.cache_store.write('widget/all', 1)\n").metadata[:cache_calls]

      expect(calls).to eq([{ type: :write, key_pattern: "'widget/all'", ttl: nil, options: {},
                             store: 'WidgetConnection.cache_store', store_origin: 'WidgetConnection.cache_store' }])
    end

    it 'orders store calls after Rails.cache calls and excludes a bare key method argument' do
      calls = extract(<<~RUBY).metadata[:cache_calls]
        class Widget
          def totals = Rails.cache.fetch("totals") { compute }
          def local = (store = WidgetConnection.cache_store).fetch(cache_key)
        end
      RUBY

      expect(calls.map { |c| c[:type] }).to eq(%i[fetch fetch])
      expect(calls.last.values_at(:store, :store_origin)).to eq(['(store = WidgetConnection.cache_store)'] * 2)
    end

    it 'records an injected store with a factory fallback read through attr_reader' do
      unit = extract(<<~RUBY)
        class ThrottleCache
          attr_reader :store, :ttl
          def initialize(store: nil)
            @store = store || LedgerConnection.cache_store(namespace: self.class.to_s)
          end
          def remember_failure(key) = store.write(key, FAILURE_MARKER, expires_in: FAILURE_TTL)
          def remember(key, result) = store.write(key, Snapshot.dump(result), expires_in: TTL)
          def lookup(key) = store.read(key)
        end
      RUBY

      calls = unit.metadata[:cache_calls]
      expect(calls.map { |c| [c[:type], c[:key_pattern], c[:ttl], c[:store]] }).to eq(
        [[:write, 'key', 'FAILURE_TTL', 'store'], [:write, 'key', 'TTL', 'store'], [:read, 'key', nil, 'store']]
      )
      origin = 'LedgerConnection.cache_store(namespace: self.class.to_s)'
      expect(calls.map { |c| c[:store_origin] }.uniq).to eq([origin])
      expect(unit.metadata[:cache_strategy]).to eq(:low_level)
    end

    it 'treats a cache_store factory call with arguments as a store' do
      calls = extract(<<~RUBY).metadata[:cache_calls]
        class Widget
          def lookup(key)
            store = WidgetConnection.cache_store(namespace: "widgets")
            store.read(key)
          end
        end
      RUBY

      expect(calls.map { |c| c.values_at(:type, :store, :store_origin) }).to eq(
        [[:read, 'store', 'WidgetConnection.cache_store(namespace: "widgets")']]
      )
    end

    it 'treats a fallback with a store on either side as a store' do
      calls = extract(<<~RUBY).metadata[:cache_calls]
        class Widget
          def initialize(given) = @cache = given || ActiveSupport::Cache.lookup_store(:memory_store)
          def other(given) = (given or WidgetConnection.cache_store).fetch("widget")
          def lookup(key) = @cache.read(key)
        end
      RUBY

      expect(calls.map { |c| c.values_at(:type, :store, :store_origin) }).to eq(
        [[:fetch, '(given or WidgetConnection.cache_store)', '(given or WidgetConnection.cache_store)'],
         [:read, '@cache', 'ActiveSupport::Cache.lookup_store(:memory_store)']]
      )
    end

    it 'follows readers, hand-written readers, and aliases of a bound instance variable' do
      calls = extract(<<~RUBY).metadata[:cache_calls]
        class Widget
          attr_accessor :cache
          attr_reader :other
          alias_method "kv", "cache"
          alias kv2 kv
          def initialize = @cache = WidgetConnection.cache_store
          def backing = @cache
          def a(key) = cache.read(key)
          def b(key) = kv.read(key)
          def c(key) = kv2.read(key)
          def d(key) = backing.read(key)
          def e(key) = other.read(key)
        end
      RUBY

      expect(calls.map { |c| c[:store] }).to eq(%w[cache kv kv2 backing])
      expect(calls.map { |c| c[:store_origin] }.uniq).to eq(['WidgetConnection.cache_store'])
    end

    it 'takes the first binding in source order as the origin, and truncates it' do
      long = "WidgetConnection.cache_store(namespace: #{'x' * 150})"
      calls = extract(<<~RUBY).metadata[:cache_calls]
        class Widget
          def first = @cache = #{long}
          def second = @cache = ActiveSupport::Cache.lookup_store(:memory_store)
          def lookup(key) = @cache.read(key)
        end
      RUBY

      expect(calls.map { |c| c[:store_origin] }).to eq([long[0, 120]])
    end

    it 'ignores write-like calls on receivers that are not cache stores' do
      unit = extract(<<~RUBY)
        class Widget
          def store = Store.first
          def settings = Rails.application.config.cache_store
          def persist
            record = Store.find(id)
            record.write("widget", 1)
            store.fetch("widget")
            settings.fetch(0)
          end
        end
      RUBY

      expect(unit).to be_nil
    end

    it 'ignores commented-out store calls' do
      unit = extract(<<~RUBY)
        class Widget
          CACHE = ActiveSupport::Cache.lookup_store(:memory_store)
          # CACHE.write("widget", 1)
        end
      RUBY

      expect(unit).to be_nil
    end

    it 'scopes local store bindings to their own method and does not leak to other methods' do
      calls = extract(<<~RUBY).metadata[:cache_calls]
        class Widget
          def before_sync(store)
            store.write("unrelated.csv")
          end

          def sync
            store = WidgetConnection.cache_store
            store.write("widget/sync", 1)
          end

          def export(store)
            store.write("unrelated.json")
            store.read("unrelated.json")
          end

          def write_file
            store = File.open("out.txt", "w")
            store.write("hello")
          end
        end
      RUBY

      expect(calls.map { |c| [c[:type], c[:key_pattern], c[:store]] })
        .to eq([[:write, '"widget/sync"', 'store']])
    end

    it 'respects statement order, reassignment, multi-assignment, and block scoping for locals' do
      calls = extract(<<~RUBY).metadata[:cache_calls]
        class Widget
          def run(store, items)
            store.write("param_before_rebind")
            store = WidgetConnection.cache_store
            store.read("after_bind")
            items.each { store.fetch("inside_closure") }
            items.each { |store| store.write("shadowed_by_block_param") }
            store.delete("outer_preserved_after_shadow")
            store = File.open("out.txt", "w")
            store.write("after_reassigned_non_store")

            block_only = nil
            items.each do
              local_only = ActiveSupport::Cache.lookup_store(:memory_store)
              local_only.read("inside_block_local")
              block_only = WidgetConnection.cache_store
            end
            block_only.exist?("captured_outer_from_block")

            block_only, _other = [File.open("x"), 1]
            block_only.write("after_multi_write_clear")
          end
        end
      RUBY

      expect(calls.map { |c| [c[:type], c[:key_pattern], c[:store]] }).to eq(
        [
          [:read, '"after_bind"', 'store'],
          [:fetch, '"inside_closure"', 'store'],
          [:delete, '"outer_preserved_after_shadow"', 'store'],
          [:read, '"inside_block_local"', 'local_only'],
          [:exist, '"captured_outer_from_block"', 'block_only']
        ]
      )
    end

    it 'resolves a helper method returning its own local store without polluting unrelated methods' do
      calls = extract(<<~RUBY).metadata[:cache_calls]
        class Widget
          def good_store
            s = WidgetConnection.cache_store
            s
          end

          def unrelated_store
            s = File.open("out.txt", "w")
            s
          end

          def run
            good_store.read("hit")
            unrelated_store.write("miss")
          end
        end
      RUBY

      expect(calls.map { |c| [c[:type], c[:key_pattern], c[:store]] })
        .to eq([[:read, '"hit"', 'good_store']])
    end

    it 'clears local store bindings on compound &&= and operator reassignments' do
      calls = extract(<<~RUBY).metadata[:cache_calls]
        class Widget
          def run(path)
            s = WidgetConnection.cache_store
            s.read("before_and_write")
            s &&= File.open(path)
            s.write("hello")

            other = WidgetConnection.cache_store
            other += 1
            other.write("after_op_write")
          end
        end
      RUBY

      expect(calls.map { |c| [c[:type], c[:key_pattern], c[:store]] })
        .to eq([[:read, '"before_and_write"', 's']])
    end

    it 'does not bind a cache store through &&= when the incoming local is nil or false' do
      calls = extract(<<~RUBY).metadata[:cache_calls]
        class Widget
          def run
            missing = nil
            missing &&= WidgetConnection.cache_store
            missing&.read("missing")

            disabled = false
            disabled &&= WidgetConnection.cache_store
            disabled.read("disabled")

            store = WidgetConnection.cache_store
            store &&= SecondaryConnection.cache_store
            store.read("present")
          end
        end
      RUBY

      expect(calls.map { |c| c.values_at(:key_pattern, :store_origin) })
        .to eq([['"present"', 'SecondaryConnection.cache_store']])
    end

    it 'tracks truthy non-stores and skips writes in short-circuited assignments' do
      calls = extract(<<~RUBY).metadata[:cache_calls]
        def run
          store = Object.new
          store &&= WidgetConnection.cache_store
          flag = true
          flag ||= (store = nil)
          missing = nil
          missing &&= (store = false)
          store.read("retained")
        end
      RUBY

      expect(calls.map { |c| c[:key_pattern] }).to eq(['"retained"'])
    end

    {
      regexp: '/ready/', interpolated_regexp: "/\#{name}/", string: %("\#{name}"),
      symbol: %(:"\#{name}"), range: '1..2', rational: '1r', imaginary: '2i'
    }.each do |kind, literal|
      it "preserves a store on the skipped RHS of a truthy #{kind} guard" do
        calls = extract(<<~RUBY)&.metadata&.fetch(:cache_calls) || []
          def run(name)
            store = WidgetConnection.cache_store
            flag = #{literal}
            flag ||= (store = nil)
            store.read("retained")
          end
        RUBY

        expect(calls.map { |c| c.values_at(:key_pattern, :store_origin) }).to eq(
          [['"retained"', 'WidgetConnection.cache_store']]
        )
      end
    end

    it 'assigns positional local origins from the old bindings before writing any of them' do
      calls = extract(<<~RUBY).metadata[:cache_calls]
        def run
          store = WidgetConnection.cache_store
          store, count = store, 1
          other = SecondaryConnection.cache_store
          store, other = other, store
          store.read("first")
          other.read("second")
          saved, ignored = store, (store = nil)
          saved.read("captured_before_later_write")
        end
      RUBY

      expect(calls.map { |c| c[:store_origin] }).to eq(
        %w[SecondaryConnection.cache_store WidgetConnection.cache_store SecondaryConnection.cache_store]
      )
    end

    it 'looks up Rails callbacks on instances without borrowing the class helper' do
      calls = extract(<<~RUBY)&.metadata&.fetch(:cache_calls) || []
        class Reader < ApplicationRecord
          def backend = Primary.cache_store
          def self.backend = File.open(path)
          after_commit { backend.delete("hit") }
          self.before_save { backend.read("saved") }
        end
        class Writer < ApplicationRecord
          def backend = File.open(path)
          def self.backend = Secondary.cache_store
          after_commit { backend.delete("miss") }
        end
      RUBY

      expect(calls.map { |c| c.values_at(:key_pattern, :store_origin) }).to eq(
        [['"hit"', 'Primary.cache_store'], ['"saved"', 'Primary.cache_store']]
      )
    end

    it 'uses the selected conditional result for a local assignment' do
      calls = extract(<<~RUBY)&.metadata&.fetch(:cache_calls) || []
        store = Primary.cache_store
        store = true ? store : nil
        store.read("hit")
        store = false ? store : nil
        store&.read("miss")
      RUBY

      expect(calls.map { |c| c.values_at(:key_pattern, :store_origin) }).to eq([['"hit"', 'Primary.cache_store']])
    end

    ['while false; store = nil; end', 'until true; store = nil; end', 'while ready?; store = nil; end',
     'false && (store = nil)', 'true || (store = nil)', 'ready? && (store = nil)', 'ready? || (store = nil)',
     '[].each { store = nil }', 'item&.tap { store = nil }'].each do |expression|
      it "retains the incoming cache store when a write may be skipped in #{expression}" do
        calls = extract(<<~RUBY)&.metadata&.fetch(:cache_calls) || []
          store = Primary.cache_store
          #{expression}
          store.read("hit")
        RUBY

        expect(calls.map { |c| c.values_at(:key_pattern, :store_origin) }).to eq([['"hit"', 'Primary.cache_store']])
      end
    end

    %w[tap then yield_self].each do |method|
      it "applies captured writes from an unconditional #{method} block" do
        calls = extract(<<~RUBY)&.metadata&.fetch(:cache_calls) || []
          store = Primary.cache_store
          Object.new.#{method} { store = nil }
          store&.read(:stale)
        RUBY

        expect(calls).to be_empty
      end
    end

    it 'allows a custom then method to return without yielding' do
      calls = extract(<<~RUBY)&.metadata&.fetch(:cache_calls) || []
        class Receiver
          def then = nil
        end
        store = Primary.cache_store
        Receiver.new.then { store = nil }
        store.read("kept")
      RUBY

      expect(calls.map { |c| c.values_at(:key_pattern, :store_origin) }).to eq([['"kept"', 'Primary.cache_store']])
    end

    %w[while until].each do |keyword|
      it "carries a store into the next #{keyword} iteration without repeating call sites" do
        calls = extract(<<~RUBY)&.metadata&.fetch(:cache_calls) || []
          store = nil
          #{keyword} ready?
            store&.read("previous")
            store = WidgetConnection.cache_store
            store.read("current")
          end
        RUBY

        expect(calls.map { |c| c.values_at(:key_pattern, :store_origin) }).to eq(
          [['"previous"', 'WidgetConnection.cache_store'], ['"current"', 'WidgetConnection.cache_store']]
        )
      end
    end

    it 'follows loop-carried copies to a store without a pass limit or duplicate reads' do
      scanner = Woods::Extractors::CacheStoreCalls
      [2, 48, 192].each do |length|
        locals = Array.new(length) { |index| "slot_#{index}" }
        source = [
          *locals.map { |name| "#{name} = nil" },
          'while more?', 'slot_0&.read(:hit)',
          *locals.each_cons(2).map { |target, source_name| "#{target} = #{source_name}" },
          "#{locals.last} = Primary.cache_store", 'end'
        ].join("\n")
        calls = scanner.find(source)
        expect(calls.map { |c| c.values_at(:key_pattern, :store_origin) }).to eq([[':hit', 'Primary.cache_store']])
      end
    end

    it 'keeps cycles without a store and overwritten loop assignments out of the result' do
      calls = Woods::Extractors::CacheStoreCalls.find(<<~RUBY)
        a = b = store = nil
        while more?
          a&.read(:cycle)
          store&.read(:cleared)
          a, b = b, a
          store = Primary.cache_store
          store = nil
        end
      RUBY

      expect(calls).to be_empty
    end

    it 'retains both unresolved helper arms regardless of which returns the store' do
      [%w[empty backend], %w[backend empty]].each do |first, second|
        calls = Woods::Extractors::CacheStoreCalls.find(<<~RUBY)
          def routed
            if ready?
              store = #{first}
            else
              store = #{second}
            end
            store
          end
          def missing = nil
          def origin = Secondary.cache_store
          alias empty missing
          alias backend origin
          routed&.read(:hit)
        RUBY

        expect(calls.map { |c| c.values_at(:key_pattern, :store_origin) }).to eq([[':hit', 'Secondary.cache_store']])
      end
    end

    it 'keeps an incoming store when a for loop has no iterations' do
      calls = Woods::Extractors::CacheStoreCalls.find(<<~RUBY)
        store = Primary.cache_store
        for item in []
          store = nil
        end
        store&.read(:after)
      RUBY

      expect(calls.map { |call| call[:key_pattern] }).to eq([':after'])
    end

    ['2.times do', 'for item in [1, 2]'].each do |iteration|
      it "carries a store to the second iteration of #{iteration}" do
        calls = Woods::Extractors::CacheStoreCalls.find(<<~RUBY)
          store = nil
          #{iteration}
            store&.read(:later)
            store = Primary.cache_store
          end
        RUBY

        expect(calls.map { |call| call[:key_pattern] }).to eq([':later'])
      end
    end

    it 'does not carry an unreachable assignment past an unconditional break' do
      calls = Woods::Extractors::CacheStoreCalls.find(<<~RUBY)
        store = nil
        while more?
          store&.read(:never)
          break
          store = Primary.cache_store
        end
      RUBY

      expect(calls).to be_empty
    end

    it 'prefers the first branch store even when its alias resolves later' do
      calls = Woods::Extractors::CacheStoreCalls.find(<<~RUBY)
        def origin = Primary.cache_store
        alias backend origin
        def routed
          if ready?
            store = backend
          else
            store = Secondary.cache_store
          end
          store
        end
        routed.read(:hit)
      RUBY

      expect(calls.map { |call| call[:store_origin] }).to eq(['Primary.cache_store'])
    end

    it 'distinguishes a nested Object from the core class for single-yield calls' do
      calls = Woods::Extractors::CacheStoreCalls.find(<<~RUBY)
        module Example
          class Object
            def then = nil
          end
          store = Primary.cache_store
          Object.new.then { store = nil }
          store.read(:kept)
          ::Object.new.then { store = nil }
          store&.read(:cleared)
        end
      RUBY

      expect(calls.map { |call| call[:key_pattern] }).to eq([':kept'])
    end

    it 'retains a store across an unknown guard and an expression with two possible results' do
      calls = Woods::Extractors::CacheStoreCalls.find(<<~RUBY)
        def run(flag)
          store = Primary.cache_store
          flag ||= (store = nil)
          store&.read(:guard)
          selected = ready? ? Secondary.cache_store : nil
          selected&.read(:choice)
        end
      RUBY

      expect(calls.map { |call| call[:key_pattern] }).to eq(%w[:guard :choice])
    end

    it 'evaluates logical assignments against each reachable loop input' do
      calls = Woods::Extractors::CacheStoreCalls.find(<<~RUBY)
        flag = nil
        other = true
        unchanged = nil
        2.times do
          flag &&= Primary.cache_store
          other ||= Secondary.cache_store
          unchanged &&= Primary.cache_store
          flag&.read(:second)
          other&.read(:fallback)
          unchanged&.read(:never)
          flag = true
          other = false
        end
        once = nil
        1.times do
          once &&= Primary.cache_store
          once&.read(:never)
          once = true
        end
      RUBY

      expect(calls.map { |call| call[:key_pattern] }).to eq(%w[:second :fallback])
    end

    it 'uses the incoming value of a loop guard before any repeated assignment' do
      calls = Woods::Extractors::CacheStoreCalls.find(<<~RUBY)
        store = nil
        while more?
          store ||= Primary.cache_store
          store.read(:hit)
        end
      RUBY

      expect(calls.map { |call| call[:key_pattern] }).to eq([':hit'])
    end

    it 'respects the loop target, iteration count and unconditional exit' do
      calls = Woods::Extractors::CacheStoreCalls.find(<<~RUBY)
        store = Primary.cache_store
        for store in [nil]
          store&.read(:target)
        end
        store&.read(:after)
        a = b = nil
        2.times do
          a&.read(:third)
          a = b
          b = Primary.cache_store
        end
        cache = nil
        while more?
          cache&.read(:never)
          cache = Primary.cache_store
          break
        end
      RUBY

      expect(calls).to be_empty
    end

    it 'distinguishes empty and repeated literal array iterations' do
      calls = Woods::Extractors::CacheStoreCalls.find(<<~RUBY)
        store = Primary.cache_store
        [].each { store.read(:never) }
        store = nil
        [1, 2].each do
          store&.read(:hit)
          store = Secondary.cache_store
        end
      RUBY

      expect(calls.map { |call| call[:key_pattern] }).to eq([':hit'])
    end

    it 'distinguishes an uninitialized local from a parameter when deciding whether to visit the RHS' do
      calls = Woods::Extractors::CacheStoreCalls.find(<<~RUBY)
        def run(flag)
          missing &&= Primary.cache_store
          missing&.read(:never)
          flag &&= Secondary.cache_store
          flag&.read(:possible)
          store = Primary.cache_store
          unset ||= (store = nil)
          store&.read(:cleared)
        end
      RUBY

      expect(calls.map { |call| call[:key_pattern] }).to eq([':possible'])
    end

    it 'keeps a conditional exit value after the loop without feeding it into another iteration' do
      calls = Woods::Extractors::CacheStoreCalls.find(<<~RUBY)
        store = nil
        while more?
          store&.read(:never)
          if done?
            store = Primary.cache_store
            break
          end
        end
        store&.read(:after)
      RUBY

      expect(calls.map { |call| call[:key_pattern] }).to eq([':after'])
    end

    it 'captures conditional results before joining local writes' do
      calls = Woods::Extractors::CacheStoreCalls.find(<<~RUBY)
        store = nil
        selected = if ready?
                     store
                   else
                     store = Primary.cache_store
                     nil
                   end
        selected&.read(:never)
        store&.read(:possible)
        other = unless ready?
                  store = Secondary.cache_store
                  store
                else
                  store = nil
                end
        other&.read(:selected)
      RUBY

      expect(calls.map { |c| c[:key_pattern] }).to eq(%w[:possible :selected])
    end

    it 'distinguishes missing conditional arms from unknown expressions' do
      calls = Woods::Extractors::CacheStoreCalls.find(<<~RUBY)
        flag = if false
                 true
               end
        flag &&= Primary.cache_store
        flag&.read(:never)
        flag ||= Secondary.cache_store
        flag.read(:fallback)
        other = unless true then true end
        other &&= Primary.cache_store
        other&.read(:never)
        nested = if true then (if nil then true end) end
        nested &&= Primary.cache_store
        nested&.read(:never)
        unknown = if true then lookup(1) end
        unknown &&= Primary.cache_store
        unknown&.read(:possible)
      RUBY

      expect(calls.map { |c| [c[:key_pattern], c[:store_origin]] }).to eq(
        [[':fallback', 'Secondary.cache_store'], [':possible', 'Primary.cache_store']]
      )
    end

    it 'preserves the skipped guard value through chained logical assignments' do
      calls = Woods::Extractors::CacheStoreCalls.find(<<~RUBY)
        flag = ready? ? true : false
        flag &&= false
        flag &&= Wrong.cache_store
        flag ||= Primary.cache_store
        flag.read(:hit)
        other = ready? ? true : false
        other ||= true
        other ||= Wrong.cache_store
        other&.read(:never)
        other &&= Secondary.cache_store
        other.read(:second)
      RUBY

      expect(calls.map { |c| [c[:key_pattern], c[:store_origin]] }).to eq(
        [[':hit', 'Primary.cache_store'], [':second', 'Secondary.cache_store']]
      )
    end

    it 'keeps both possible truth values through logical assignments' do
      calls = Woods::Extractors::CacheStoreCalls.find(<<~RUBY)
        flag = ready? ? true : false
        other = flag
        flag &&= Primary.cache_store
        other ||= Secondary.cache_store
        flag&.read(:yes)
        other&.read(:no)
        same = ready? ? false : nil
        same &&= Secondary.cache_store
        same&.read(:never)
      RUBY

      expect(calls.map { |c| c[:key_pattern] }).to eq(%w[:yes :no])
    end

    it 'keeps a mixed guard returned by a method and resets counts for sibling loops' do
      calls = Woods::Extractors::CacheStoreCalls.find(<<~RUBY)
        def enabled
          result = ready? ? true : false
          result
        end
        flag = enabled
        flag &&= Primary.cache_store
        flag&.read(:guard)
        a = b = c = d = nil
        2.times do
          a = b
          b = Primary.cache_store
        end
        2.times do
          c&.read(:sibling)
          c = a
        end
      RUBY

      expect(calls.map { |c| c[:key_pattern] }).to eq(%w[:guard :sibling])
    end

    it 'respects the last reachable iteration of nested literal loops' do
      [[2, 2], [2, 3], [3, 2], [2, 2, 2]].each do |counts|
        total = counts.reduce(:*)
        locals = Array.new(total) { |i| "slot_#{i}" }
        code = [*locals.map { |name| "#{name} = nil" }, *counts.map { |n| "#{n}.times do" },
                'slot_0&.read(:never)', 'slot_1&.read(:last)',
                *locals.each_cons(2).map { |to, from| "#{to} = #{from}" },
                "#{locals.last} = Primary.cache_store", *Array.new(counts.size, 'end')].join("\n")
        expect(Woods::Extractors::CacheStoreCalls.find(code).map { |c| c[:key_pattern] }).to eq([':last'])
      end
    end

    it 'bounds repeated visits across nested loops and keeps distinct reads of the same key' do
      scanner = Woods::Extractors::CacheStoreCalls
      visits = 0
      allow(scanner).to receive(:push_visit).and_wrap_original do |original, *args|
        visits += 1
        original.call(*args)
      end

      counts = [24, 96].map do |depth|
        visits = 0
        source = ['store = nil', *Array.new(depth, 'while more?'),
                  'store&.read(:key)', 'store&.read(:key)', 'store = Primary.cache_store',
                  *Array.new(depth, 'end')].join("\n")
        expect(scanner.find(source).map { |call| call[:key_pattern] }).to eq(%w[:key :key])
        visits
      end
      expect(counts.last).to be <= counts.first * 4
    end

    it 'keeps a later helper result through a possibly skipped block' do
      calls = extract(<<~RUBY)&.metadata&.fetch(:cache_calls) || []
        def routed
          store = base_store
          [].each { store = nil }
          store
        end

        def base_store
          origin = WidgetConnection.cache_store
          origin
        end

        routed.read("hit")
      RUBY

      expect(calls.map do |c|
        c.values_at(:key_pattern, :store_origin)
      end).to eq([['"hit"', 'WidgetConnection.cache_store']])
    end

    it 'visits the receiver before a tap block and keeps block parameters local' do
      calls = extract(<<~RUBY)&.metadata&.fetch(:cache_calls) || []
        (store = Primary.cache_store).tap { |store| store = nil }
        store.read("after")
      RUBY

      expect(calls.map { |c| c.values_at(:key_pattern, :store_origin) }).to eq([['"after"', 'Primary.cache_store']])
    end

    it 'skips unreachable reads and applies mandatory writes' do
      calls = extract(<<~RUBY)&.metadata&.fetch(:cache_calls) || []
        store = Primary.cache_store
        false && store.read("short")
        store.read("loop") until true
        true && (store = nil)
        store&.read("cleared")
        store = Secondary.cache_store
        begin
          store = nil
        end while false
        store&.read("post")
      RUBY

      expect(calls).to be_empty
    end

    it 'starts sibling rescue clauses with the same incoming store' do
      calls = extract(<<~RUBY)&.metadata&.fetch(:cache_calls) || []
        def run
          store = Primary.cache_store
          begin
            work!
          rescue IOError
            store = nil
          rescue ArgumentError
            store.read("retry")
          end
        end
      RUBY

      expect(calls.map { |c| c.values_at(:key_pattern, :store_origin) }).to eq([['"retry"', 'Primary.cache_store']])
    end

    it 'keeps rescue origins from entry and earlier writes separate from the successful path' do
      calls = extract(<<~RUBY)&.metadata&.fetch(:cache_calls) || []
        def run
          store = Primary.cache_store
          begin
            acquired = Secondary.cache_store
            work!
            store = nil
            acquired = nil
            store&.read("cleared")
          rescue
            store.read("entry")
            acquired&.read("acquired")
          else
            store&.read("success")
            acquired&.read("also_cleared")
          end
        end
      RUBY

      expect(calls.map { |c| c.values_at(:key_pattern, :store_origin) }).to eq(
        [['"entry"', 'Primary.cache_store'], ['"acquired"', 'Secondary.cache_store']]
      )
    end

    it 'settles nested writes before entering a sibling arm or overwriting the local' do
      calls = extract(<<~RUBY).metadata[:cache_calls]
        def run(flag)
          store = Original.cache_store
          if flag
            store = nil
            if inner
              if deep
                store = First.cache_store
              end
            end
          else
            store.read("sibling")
            if another
              store = Second.cache_store
            end
          end
          store.read("joined")
          store = nil
          store&.read("gone")
        end
      RUBY

      expect(calls.map { |c| c.values_at(:key_pattern, :store_origin) }).to eq(
        [['"sibling"', 'Original.cache_store'], ['"joined"', 'First.cache_store']]
      )
    end

    it 'keeps the untouched first arm ahead of a store assigned deep inside an else' do
      calls = extract(<<~RUBY).metadata[:cache_calls]
        def run(flag)
          store = Initial.cache_store
          if flag
            work!
          else
            if inner
              store = Later.cache_store
            end
          end
          store.read("joined")
        end
      RUBY

      expect(calls.map { |c| c[:store_origin] }).to eq(['Initial.cache_store'])
    end

    it 'joins distinct names after nested branches with linear measured work' do
      measure = lambda do |depth|
        opening = Array.new(depth) { |i| "if flag\nstore_#{i} = WidgetConnection.cache_store\n" }.join
        reads = Array.new(depth) { |i| "store_#{i}&.read(#{i})\n" }.join
        source = "def run(flag)\n#{opening}#{"end\n" * depth}#{reads}end\n"
        scanner = Woods::Extractors::CacheStoreCalls
        root = Prism.parse(source).value
        bound = scanner.send(:bound_names, scanner.send(:all_nodes, root))
        scope = scanner.const_get(:ScopeStack).new(root)
        entries = []
        scanner.send(:walk_node, root, bound, scope, entries)
        expect(entries.size).to eq(depth)
        expect(scope.join_work).to be >= depth
        [scope.work_count, scope.join_work]
      end

      small, small_joins = measure.call(20)
      large, large_joins = measure.call(200)
      expect(large_joins).to be <= small_joins * 12
      expect(large).to be <= small * 12
    end

    it 'keeps captured locals but changes implicit helper lookup when a block changes self' do
      calls = extract(<<~RUBY).metadata[:cache_calls]
        class Reader
          def backend = Primary.cache_store
          def run(other)
            local = Captured.cache_store
            other.instance_exec do
              backend.read("miss")
              local.read("captured")
            end
            other.each { backend.read("ordinary") }
          end
        end
      RUBY

      expect(calls.map { |c| c.values_at(:key_pattern, :store_origin) }).to eq(
        [['"captured"', 'Captured.cache_store'], ['"ordinary"', 'Primary.cache_store']]
      )
    end

    it 'isolates methods declared together in a block and runs define_method on the instance side' do
      calls = extract(<<~RUBY)&.metadata&.fetch(:cache_calls) || []
        module WidgetCaching
          class_methods do
            def backend = Concern.cache_store
            def cached_widget = backend.read("hit")
          end
          class_methods do
            def unrelated = backend.read("miss")
          end
        end
        class Reader
          def backend = Primary.cache_store
          def self.backend = Other.cache_store
          define_method(:run) { backend.read("instance") }
        end
      RUBY

      expect(calls.map { |c| c[:store_origin] }).to eq(%w[Concern.cache_store Primary.cache_store])
    end

    ['def preferred; end', 'def preferred; value = false; end'].each do |body|
      it "selects the fallback after #{body}" do
        calls = extract(<<~RUBY)&.metadata&.fetch(:cache_calls) || []
          def routed
            cache = preferred
            cache ||= Fallback.cache_store
            cache
          end
          #{body}
          def run = routed.read("hit")
        RUBY

        expect(calls.map { |c| c[:store_origin] }).to eq(['Fallback.cache_store'])
      end
    end

    ['def preferred = Primary.cache_store', 'def preferred = false'].each do |body|
      it "uses the resulting local value of a final conditional write with #{body}" do
        calls = extract(<<~RUBY)&.metadata&.fetch(:cache_calls) || []
          def routed
            cache = preferred
            cache ||= Fallback.cache_store
          end
          #{body}
          def run = routed.read("hit")
        RUBY

        expected = body.include?('Primary') ? 'Primary.cache_store' : 'Fallback.cache_store'
        expect(calls.map { |c| c[:store_origin] }).to eq([expected])
      end
    end

    it 'keeps possible stores after conditional and rescue writes without leaking across branches' do
      calls = extract(<<~RUBY)&.metadata&.fetch(:cache_calls) || []
        def run(flag)
          store = Primary.cache_store
          store = nil unless flag
          store&.read("unless")
          if flag
            selected = Secondary.cache_store
          else
            selected.read("unrelated")
            selected = File.open(path)
          end
          selected.read("branch")
          begin
            work
          rescue
            store = nil
          end
          store&.read("rescue")
          if flag
            store = nil
          else
            store = false
          end
          store&.read("gone")
          store = Primary.cache_store
          store = nil if true
          store&.read("cleared")
          store = Secondary.cache_store unless true
          store&.read("unreachable")
        end
      RUBY

      expect(calls.map { |c| c[:key_pattern] }).to eq(['"unless"', '"branch"', '"rescue"'])
    end

    it 'does not commit a fallback before a preferred helper has resolved' do
      calls = extract(<<~RUBY).metadata[:cache_calls]
        def run = routed.read("hit")
        def routed
          cache = preferred
          cache ||= Fallback.cache_store
          cache
        end
        alias preferred actual
        def actual = Primary.cache_store
      RUBY

      expect(calls.map { |c| c[:store_origin] }).to eq(['Primary.cache_store'])
    end

    %w[nil false].each do |literal|
      it "selects a store fallback when the preferred helper returns #{literal}" do
        calls = extract(<<~RUBY)&.metadata&.fetch(:cache_calls) || []
          def run = routed.read("hit")
          def routed
            cache = preferred
            cache ||= Fallback.cache_store
            cache
          end
          def preferred = #{literal}
          def miss = preferred.read("not_a_store")
        RUBY

        expect(calls.map { |c| c.values_at(:key_pattern, :store_origin) }).to eq(
          [['"hit"', 'Fallback.cache_store']]
        )
      end
    end

    it 'carries falsey helper results through local returns, aliases, and forwarders' do
      calls = extract(<<~RUBY)&.metadata&.fetch(:cache_calls) || []
        def routed
          cache = forwarded
          cache ||= Fallback.cache_store
          cache
        end
        def forwarded = renamed
        alias_method :renamed, :original
        def original
          value = false
          value
        end
        def run = routed.read("hit")
      RUBY

      expect(calls.map { |c| c[:store_origin] }).to eq(['Fallback.cache_store'])
    end

    it 'resolves a late store alias without a same-named helper in another class masking it' do
      calls = extract(<<~RUBY)&.metadata&.fetch(:cache_calls) || []
        class Other
          def preferred = false
        end

        class Reader
          def run = routed.read("hit")
          def routed
            cache = preferred
            cache ||= Fallback.cache_store
            cache
          end
          def primary = Primary.cache_store
          alias preferred primary
        end
      RUBY

      expect(calls.map { |c| c.values_at(:key_pattern, :store_origin) }).to eq(
        [['"hit"', 'Primary.cache_store']]
      )
    end

    it 'does not use a helper from a different class to resolve an unproven guard' do
      calls = extract(<<~RUBY)&.metadata&.fetch(:cache_calls) || []
        class Other
          def preferred = nil
        end

        class Reader
          def run = routed.read("miss")
          def routed
            cache = preferred
            cache ||= Fallback.cache_store
            cache
          end
        end
      RUBY

      expect(calls).to be_empty
    end

    it 'keeps instance helpers separate from aliases of singleton helpers' do
      calls = extract(<<~RUBY)&.metadata&.fetch(:cache_calls) || []
        class Reader
          def primary = false
          def instance_run = primary.read("not_a_store")
          def self.primary = Primary.cache_store
          class << self
            alias preferred primary
            def routed
              cache = preferred
              cache ||= Fallback.cache_store
              cache
            end
          end
          def self.run = routed.read("hit")
        end
      RUBY

      expect(calls.map { |c| c[:store_origin] }).to eq(['Primary.cache_store'])
    end

    it 'does not guess the owner of an explicit-receiver definition' do
      calls = extract(<<~RUBY)&.metadata&.fetch(:cache_calls) || []
        class Reader
          def Other.preferred = false
          def self.run = routed.read("miss")
          def self.routed
            cache = preferred
            cache ||= Fallback.cache_store
            cache
          end
        end
      RUBY

      expect(calls).to be_empty
    end

    it 'leaves unknown guards pending rather than assuming a store fallback' do
      calls = extract(<<~RUBY)&.metadata&.fetch(:cache_calls) || []
        def routed
          cache = unknown
          cache ||= Fallback.cache_store
          cache
        end
        def unknown = external.lookup
        def run = routed.read("miss")
      RUBY

      expect(calls).to be_empty
    end

    it 'waits for a late store on the selected branch after a falsey helper wakes the guard' do
      calls = extract(<<~RUBY)&.metadata&.fetch(:cache_calls) || []
        def routed
          cache = preferred
          cache ||= alternative
          cache
        end
        alias preferred absent
        def absent = false
        alias detour seed
        alias intermediate detour
        alias alternative intermediate
        def seed = Fallback.cache_store
        def run = routed.read("hit")
      RUBY

      expect(calls.map { |c| c[:store_origin] }).to eq(['Fallback.cache_store'])
    end

    it 'resolves local helper forwarding through later aliases and terminates on cycles' do
      calls = extract(<<~RUBY).metadata[:cache_calls]
        def run = top.read("hit")
        def top
          cache = middle
          cache
        end

        def alias_target
          cache = tail
          cache
        end
        alias middle alias_target
        def tail = WidgetConnection.cache_store

        def cycle_a
          cache = cycle_b
          cache
        end
        def cycle_b = cycle_a
        def miss = cycle_b.read("miss")
      RUBY

      expect(calls.map { |c| c[:key_pattern] }).to eq(['"hit"'])
    end

    it 'does not replay a helper body for calls unrelated to the returned binding' do
      scanner = Woods::Extractors::CacheStoreCalls
      visits = 0
      allow(scanner).to receive(:push_visit).and_wrap_original do |original, *args|
        visits += 1
        original.call(*args)
      end

      measure = lambda do |size|
        visits = 0
        calls = Array.new(size) { |i| "unused = helper_#{i}" }.join("\n")
        aliases = Array.new(size) { |i| "alias helper_#{i} seed" }.join("\n")
        entries = scanner.find(<<~RUBY)
          def candidate(value)
            result = value
            #{calls}
            result
          end
          #{aliases}
          def seed = WidgetConnection.cache_store
          candidate.read("miss")
          helper_0.read("hit")
        RUBY
        [entries.map { |entry| entry[:key_pattern] }, visits]
      end

      small_entries, small_work = measure.call(20)
      large_entries, large_work = measure.call(80)
      expect([small_entries, large_entries]).to eq([['"hit"'], ['"hit"']])
      expect(large_work).to be <= small_work * 4
    end

    # Count Ruby line events throughout propagation, including the conditional
    # resolver and its callers. AST visits alone miss replay of captured values.
    def measure_propagation(source)
      scanner = Woods::Extractors::CacheStoreCalls
      file, = scanner.method(:propagate_methods).source_location
      active = false
      work = 0
      trace = TracePoint.new(:call, :return, :line) do |event|
        next unless event.path == file

        if event.method_id == :propagate_methods && event.event != :line
          active = event.event == :call
        elsif active && event.event == :line
          work += 1
        end
      end
      entries = trace.enable { scanner.find(source) }
      [entries.map { |entry| entry.values_at(:key_pattern, :store_origin) }, work]
    end

    it 'resumes a nested guard chain across successive helper wake-ups without replay' do
      measure = lambda do |size|
        writes = (1..size).map { |i| "cache &&= helper_#{i}" }.join("\n")
        aliases = (1...size).map { |i| "alias helper_#{i} helper_#{i - 1}" }.join("\n")
        measure_propagation(<<~RUBY)
          def routed
            cache = helper_0
            #{writes}
            cache
          end
          alias helper_0 seed
          #{aliases}
          def helper_#{size} = Final.cache_store
          def seed = Initial.cache_store
          routed.read("chain")
        RUBY
      end

      small_entries, small_work = measure.call(24)
      large_entries, large_work = measure.call(96)
      expect(small_entries).to eq([['"chain"', 'Final.cache_store']])
      expect(large_entries).to eq(small_entries)
      expect(small_work).to be_positive
      expect(large_work).to be <= small_work * 5
    end

    it 'propagates a shared falsey alias across guarded return fan-out with bounded work' do
      measure = lambda do |size|
        branches = Array.new(size) do |i|
          <<~RUBY
            def routed_#{i}
              cache = preferred
              cache ||= Fallback#{i}.cache_store
              cache
            end
            routed_#{i}.read("fanout_#{i}")
          RUBY
        end
        measure_propagation("#{branches.join}\nalias preferred missing\ndef missing = nil\n")
      end

      small_entries, small_work = measure.call(24)
      large_entries, large_work = measure.call(96)
      expected = Array.new(96) { |i| [%("fanout_#{i}"), "Fallback#{i}.cache_store"] }
      expect(small_entries).to eq(expected.first(24))
      expect(large_entries).to eq(expected)
      expect(small_work).to be_positive
      expect(large_work).to be <= small_work * 5
    end

    it 'propagates a late guarded binding captured before later RHS and deferred writes' do
      calls = extract(<<~RUBY).metadata[:cache_calls]
        def guarded
          gate = ready
          result = nil
          gate &&= (result = forwarded)
          saved, ignored = result, (result = nil)
          -> { saved = nil }
          saved
        end

        def short_circuited
          gate = ready
          result = forwarded
          gate ||= (result = nil)
          result
        end

        def run
          guarded.read("guarded")
          short_circuited.read("short_circuited")
        end

        alias ready ready_store
        alias forwarded result_store
        def ready_store = ReadyConnection.cache_store
        def result_store = ResultConnection.cache_store
      RUBY

      expect(calls.map { |c| c.values_at(:key_pattern, :store_origin) }).to eq(
        [['"guarded"', 'ResultConnection.cache_store'], ['"short_circuited"', 'ResultConnection.cache_store']]
      )
    end

    it 'visits executable receiver/index expressions in multi-assignment targets once while clearing targets' do
      calls = extract(<<~RUBY).metadata[:cache_calls]
        class Widget
          def run(rows, values)
            s = WidgetConnection.cache_store
            rows[s.read("key")], s = values
            s.write("after_multi_clear")
          end
        end
      RUBY

      expect(calls.map { |c| [c[:type], c[:key_pattern], c[:store]] })
        .to eq([[:read, '"key"', 's']])
    end

    it 'does not apply deferred closure writes at definition time while still scanning closure bodies' do
      calls = extract(<<~RUBY).metadata[:cache_calls]
        class Widget
          def run
            store = WidgetConnection.cache_store
            a = -> { store.read("in_stabby"); store = nil; store.write("dropped_in_stabby") }
            b = lambda { store = nil }
            c = proc { store = nil }
            d = Proc.new { store = nil }
            store.read("hit")
            [a, b, c, d]
          end
        end
      RUBY

      expect(calls.map { |c| [c[:type], c[:key_pattern], c[:store]] }).to eq(
        [
          [:read, '"in_stabby"', 'store'],
          [:read, '"hit"', 'store']
        ]
      )
    end

    it 'tracks captured locals across deeply nested blocks with linear scope work' do
      build_nested = lambda do |depth|
        opening = Array.new(depth) { |i| "tap do |v#{i}|\n  store.read(\"k#{i}\")\n" }.join
        closing = "end\n" * depth
        "def run\n  store = WidgetConnection.cache_store\n#{opening}#{closing}end\n"
      end

      measure_work = lambda do |depth|
        source = build_nested.call(depth)
        root = Prism.parse(source).value
        nodes = Woods::Extractors::CacheStoreCalls.send(:all_nodes, root)
        bound = Woods::Extractors::CacheStoreCalls.send(:bound_names, nodes)
        scope = Woods::Extractors::CacheStoreCalls.const_get(:ScopeStack).new(root)
        entries = []
        Woods::Extractors::CacheStoreCalls.send(:walk_node, root, bound, scope, entries)
        [entries.size, scope.work_count]
      end

      small_entries, small_work = measure_work.call(20)
      large_entries, large_work = measure_work.call(200)

      expect(small_entries).to eq(20)
      expect(large_entries).to eq(200)
      expect(large_work).to be <= small_work * 12
    end
  end

  # ── Comments ─────────────────────────────────────────────────────────

  # Commented-out code never runs, so a cache call inside a comment is not a
  # cache call. Each engine's comment forms are blanked before scanning.
  describe 'commented-out cache calls' do
    def extract(relative, source)
      described_class.new.extract_caching_file(create_file(relative, source))
    end

    def types(relative, source)
      extract(relative, source).metadata[:cache_calls].map { |c| c[:type] }
    end

    it 'ignores ERB comment tags, including multi-line ones' do
      unit = extract('app/views/widgets/index.html.erb', <<~ERB)
        <%# cache @widgets do %>
        <%#
          cache [@widget, 'v1'] do
        %>
        <p>no cache</p>
      ERB

      expect(unit).to be_nil
    end

    it 'ignores Ruby comments inside ERB code tags' do
      expect(extract('app/views/widgets/index.html.erb', "<% # cache @widgets do %>\n")).to be_nil
    end

    it 'ignores a Ruby comment line inside a multi-line ERB code tag' do
      expect(types('app/views/widgets/index.html.erb', <<~ERB)).to eq([:fragment])
        <%
          # cache @old do
          total = @widgets.size
          # cache @older do
        %>
        <% cache [@widget, 'v1'] do %>
        <% end %>
      ERB
    end

    it 'keeps code that follows a comment line inside a multi-line ERB tag' do
      expect(types('app/views/widgets/index.html.erb', <<~ERB)).to eq([:fragment])
        <% # note
          cache @widget do %>
        <% end %>
      ERB
    end

    it 'keeps a real ERB call next to a commented one' do
      expect(types('app/views/widgets/index.html.erb', <<~ERB)).to eq([:fragment])
        <%# cache @old do %>
        <% cache [@widget, 'v1'] do %>
        <% end %>
      ERB
    end

    it 'does not read a receiver call or a Ruby method named cache as a fragment cache' do
      unit = extract('app/models/ledger.rb', <<~RUBY)
        class Ledger
          def refresh = ActiveRecord::Base.cache do
            compute
          end

          def memo = connection.cache(:x) { compute }

          def cache(key, &block) = store(key, &block)

          def total
            cache do
              compute
            end
          end
        end
      RUBY

      expect(unit).to be_nil
    end

    it 'does not read a receiver call as a fragment cache in a view' do
      expect(extract('app/views/widgets/index.html.erb', "<% ActiveRecord::Base.cache do %>\n<% end %>\n")).to be_nil
    end

    it 'ignores a HAML silent comment and its indented block' do
      expect(types('app/views/widgets/index.html.haml', <<~HAML)).to eq([:fragment])
        -# cache @old do
        -#
          - cache @older do
            = render @older

          - cache @oldest do
        - cache [@widget, 'v1'] do
          = render @widget
        - # cache @ruby_comment do
      HAML
    end

    it 'ignores Ruby line comments and =begin blocks in a model' do
      unit = extract('app/models/ledger.rb', <<~RUBY)
        class Ledger
          # Rails.cache.fetch("ledger/old") { compute }
          # "\#{cache_key}/archived"
        =begin
          Rails.cache.write("ledger/older", 1)
          caches_action :show
        =end
          def total = compute
        end
      RUBY

      expect(unit).to be_nil
    end

    it 'keeps a real Ruby call before a trailing comment' do
      expect(types('app/models/ledger.rb', <<~RUBY)).to eq([:fetch])
        class Ledger
          def total = Rails.cache.fetch("ledger/total") { compute } # Rails.cache.read("ledger/x")
        end
      RUBY
    end

    it 'ignores commented jbuilder cache blocks' do
      expect(types('app/views/widgets/show.json.jbuilder', <<~JBUILDER)).to eq([:fragment])
        # json.cache! ['old', widget] do
        json.cache! ['v2', widget] do
          json.id widget.id
        end
      JBUILDER
    end

    it 'leaves a commented caches_action out of the strategy' do
      unit = extract('app/controllers/widgets_controller.rb', <<~RUBY)
        class WidgetsController
          # caches_action :index
          def index = Rails.cache.fetch("widgets") { load }
        end
      RUBY

      expect(unit.metadata[:cache_strategy]).to eq(:low_level)
    end

    it 'reads the right key after a multibyte comment' do
      calls = extract('app/views/widgets/show.html.haml', <<~HAML).metadata[:cache_calls]
        -# Ünïcødé ☃ cache @old do
        - cache [@widget, "☃"] do
          %p hi
      HAML

      expect(calls).to eq([{ type: :fragment, key_pattern: '[@widget, "☃"]', ttl: nil, options: {} }])
    end
  end

  # ── Adversarial input complexity ─────────────────────────────────────

  # Every scan must stay linear. Ruby 3.2+ fails a slow match through
  # Regexp.timeout; older Rubies (no regex memoization, the real exposure)
  # rely on the wall-clock budget.
  describe 'adversarial input complexity' do
    # Only this extractor's own scans are timed here. The shared dependency
    # scan has its own budget in dependency_scan_complexity_spec.rb.
    before { allow_any_instance_of(described_class).to receive(:extract_dependencies).and_return([]) }

    def within_budget(&block)
      return Timeout.timeout(5, &block) unless Regexp.respond_to?(:timeout=)

      previous = Regexp.timeout
      Regexp.timeout = 1.0
      begin
        Timeout.timeout(5, &block)
      ensure
        Regexp.timeout = previous
      end
    end

    repeats = 50_000
    {
      'cache tokens with no do' => 'cache ' * repeats,
      'cache then a long blank run' => "cache#{' ' * repeats}x",
      'cache then mixed blanks' => "cache \t" * repeats,
      'conditional cache tokens' => 'cache_if ' * repeats,
      'near-miss do' => 'cache dox ' * repeats,
      'json.cache without a bang' => 'json.cache ' * repeats,
      'Rails.cache.fetch then blanks' => "Rails.cache.fetch#{' ' * repeats}x",
      'Rails.cache.read then mixed blanks' => "Rails.cache.read#{" \t" * repeats}=",
      'Rails.cache.write calls with no argument' => 'Rails.cache.write ' * repeats,
      'cache_key-prefixed words' => 'cache_keyx ' * repeats,
      'cache inside an open string' => 'cache "cache ' * repeats,
      'cache inside closed strings' => 'cache "cache " ' * repeats,
      'unclosed quotes after cache' => %(cache "x cache 'y ) * repeats,
      'escaped quotes after cache' => 'cache "\\" cache ' * repeats,
      'mixed quotes after cache' => %(cache "' cache '" ) * repeats,
      'backslash quote outside a string' => %(cache \\" cache ) * repeats,
      'backslash runs around quotes' => %(cache "\\\\" cache \\' cache ) * repeats
    }.each do |label, input|
      it "matches every cache pattern in linear time: #{label}" do
        within_budget do
          described_class::CACHE_PATTERNS.each_value { |pattern| pattern.match?(input) }
        end
      end
    end

    it 'extracts 10k near-miss lines in linear time' do
      path = create_file('app/views/widgets/index.html.erb',
                         "#{"<% cache [@widget, 'v1'] dox %>\n" * 10_000}<% cache @widget do %>\n<% end %>\n")

      unit = within_budget { described_class.new.extract_caching_file(path, :view) }
      expect(unit.metadata[:cache_calls].size).to eq(1)
    end

    it 'extracts 10k fragment caches keyed by a bare cache_key in linear time' do
      path = create_file('app/views/widgets/index.html.erb', "<% cache [cache_key, 'v1'] do %><% end %>\n" * 10_000)

      unit = within_budget { described_class.new.extract_caching_file(path, :view) }
      expect(unit.metadata[:cache_calls].map { |c| c[:type] }.uniq).to eq([:fragment])
    end

    erb_call = "\n<% cache @w do %>"
    haml_call = "- cache @w do\n"
    {
      'ERB comment tags' => ['app/views/w/a.html.erb', '<%# cache @w do %>' * repeats, erb_call],
      'ERB tags opening on blanks' => ['app/views/w/b.html.erb', "<% #{' ' * repeats}x %>" * 3, erb_call],
      'ERB tag openers' => ['app/views/w/c.html.erb', '<% ' * repeats, "%>#{erb_call}"],
      'HAML silent comment blocks' => ['app/views/w/d.html.haml', "-# c\n  - cache @w do\n" * 10_000, haml_call],
      'HAML deep indentation' => ['app/views/w/e.html.haml', "-#\n#{' ' * repeats}- cache @w do\n", haml_call],
      'Ruby comment lines' => ['app/models/w.rb', "# Rails.cache.fetch('k') { 1 }\n" * repeats,
                               "Rails.cache.fetch('k') { 1 }\n"],
      '=begin blocks' => ['app/models/x.rb', "=begin\nRails.cache.read('k')\n=end\n" * 10_000,
                          "Rails.cache.read('k')\n"]
    }.each do |label, (relative, noise, call)|
      it "blanks comments in linear time: #{label}" do
        path = create_file(relative, noise + call)

        unit = within_budget { described_class.new.extract_caching_file(path) }
        expect(unit.metadata[:cache_calls].size).to eq(1)
      end
    end

    # MatchData offsets on a UTF-8 string are counted from its start, so a
    # match loop has to work in bytes to stay linear.
    it 'finds 50k key method calls in a multibyte file in linear time' do
      path = create_file('app/models/ledger.rb', "☃ ledger.cache_key\n" * repeats)

      unit = within_budget { described_class.new.extract_caching_file(path) }
      expect(unit.metadata[:cache_calls].size).to eq(repeats)
    end

    it 'reads 10k fragment calls in a multibyte file in linear time' do
      path = create_file('app/views/w/g.html.erb', "<% cache [@w, '☃'] do %><% end %>\n" * 10_000)

      unit = within_budget { described_class.new.extract_caching_file(path) }
      expect(unit.metadata[:cache_calls].map { |c| c[:key_pattern] }.uniq).to eq(["[@w, '☃']"])
    end

    store = "CACHE = ActiveSupport::Cache.lookup_store(:memory_store)\n"
    {
      'calls on a custom store' => [store + ("CACHE.write('k', 1)\n" * repeats), repeats],
      'store bindings' => ["#{Array.new(repeats) { |i| "s#{i} = Widget.cache_store\n" }.join}s1.read(1)\n", 1],
      'deep nesting near a store' => ["#{store}x = #{'[' * 5_000}#{']' * 5_000}\nCACHE.read(1)\n", 1],
      'a long call chain off a store' => ["#{store}CACHE#{'.itself' * repeats}.read(1)\nCACHE.read(1)\n", 1],
      'write calls on other receivers' => ["#{store}#{"record.write(1)\n" * repeats}CACHE.read(1)\n", 1],
      'an alias chain declared in reverse' => [
        "#{store}#{Array.new(repeats) { |i| "alias_method :a#{repeats - i}, :a#{repeats - i - 1}\n" }.join}" \
        "def a0 = CACHE\na#{repeats}.read(1)\n", 1
      ],
      'attr readers' => ["@kv = Widget.cache_store\n#{"attr_reader :kv\n" * repeats}kv.read(1)\n", 1]
    }.each do |label, (source, count)|
      it "finds custom store calls in linear time: #{label}" do
        path = create_file('app/models/widget.rb', source)

        unit = within_budget { described_class.new.extract_caching_file(path) }
        expect(unit.metadata[:cache_calls].size).to eq(count)
      end
    end

    it 'blanks an unclosed ERB comment tag to the end of the file in linear time' do
      path = create_file('app/views/w/f.html.erb', "#{'<%# ' * repeats}\n<% cache @w do %>")

      expect(within_budget { described_class.new.extract_caching_file(path) }).to be_nil
    end

    it 'finds the end of an ERB tag in linear time' do
      source = "cache @widget do #{'-' * repeats}%>"

      within_budget { Woods::Extractors::CacheCallArguments.read(source, 0) }
    end
  end

  # ── Serialization round-trip ─────────────────────────────────────────

  describe 'serialization' do
    it 'to_h round-trips correctly' do
      path = create_file('app/controllers/products_controller.rb', <<~RUBY)
        class ProductsController
          def show
            Rails.cache.fetch("product/1") { Product.find(1) }
          end
        end
      RUBY

      unit = described_class.new.extract_caching_file(path, :controller)
      hash = unit.to_h

      expect(hash[:type]).to eq(:caching)
      expect(hash[:identifier]).to eq('app/controllers/products_controller.rb')
      expect(hash[:source_code]).to include('Rails.cache.fetch')
      expect(hash[:source_hash]).to be_a(String)
      expect(hash[:extracted_at]).to be_a(String)

      json = JSON.generate(hash)
      parsed = JSON.parse(json)
      expect(parsed['type']).to eq('caching')
    end
  end

  # ── Incremental dispatch ─────────────────────────────────────────────

  # PathDispatcher derives the caching file rules from SCAN_PATTERNS, so an
  # incremental run reaches every view engine a full extraction scans.
  describe 'incremental dispatch' do
    def caching_dispatched?(path)
      Woods::PathDispatcher.new.file_rules_for(path).map(&:extractor_key).include?(:caching)
    end

    it 'routes every scanned view engine to the caching extractor' do
      expect(caching_dispatched?('app/views/widgets/index.html.erb')).to be(true)
      expect(caching_dispatched?('app/views/widgets/index.html.haml')).to be(true)
      expect(caching_dispatched?('app/views/ledgers/show.json.jbuilder')).to be(true)
    end

    it 'does not route slim views to the caching extractor' do
      expect(caching_dispatched?('app/views/widgets/index.html.slim')).to be(false)
    end
  end
end
