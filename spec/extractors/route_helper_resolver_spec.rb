# frozen_string_literal: true

require 'spec_helper'
require 'woods/extractors/route_helper_resolver'

RSpec.describe Woods::Extractors::RouteHelperResolver do
  let(:test_class) do
    Class.new do
      include Woods::Extractors::RouteHelperResolver

      def initialize(named_routes)
        @named_routes = named_routes
        build_route_helper_map
      end
    end
  end

  # Stub Rails route objects
  let(:posts_index_route) do
    double('Route',
           defaults: { controller: 'posts', action: 'index' },
           path: double(spec: double(to_s: '/posts(.:format)')),
           verb: 'GET')
  end

  let(:new_post_route) do
    double('Route',
           defaults: { controller: 'posts', action: 'new' },
           path: double(spec: double(to_s: '/posts/new(.:format)')),
           verb: 'GET')
  end

  let(:create_post_route) do
    double('Route',
           defaults: { controller: 'posts', action: 'create' },
           path: double(spec: double(to_s: '/posts(.:format)')),
           verb: 'POST')
  end

  let(:admin_users_route) do
    double('Route',
           defaults: { controller: 'admin/users', action: 'index' },
           path: double(spec: double(to_s: '/admin/users(.:format)')),
           verb: 'GET')
  end

  let(:named_routes) do
    {
      posts: posts_index_route,
      new_post: new_post_route,
      post: create_post_route,
      admin_users: admin_users_route
    }
  end

  before do
    app = double('Rails.application', routes: double(named_routes: named_routes))
    stub_const('Rails', double(application: app))
  end

  subject { test_class.new(named_routes) }

  describe '#resolve_route_helper' do
    it 'resolves a _path helper to controller and action' do
      result = subject.resolve_route_helper('posts_path')
      expect(result).to eq({
                             controller: 'PostsController',
                             action: 'index',
                             path: '/posts',
                             verb: 'GET'
                           })
    end

    it 'resolves a _url helper to controller and action' do
      result = subject.resolve_route_helper('new_post_url')
      expect(result).to eq({
                             controller: 'PostsController',
                             action: 'new',
                             path: '/posts/new',
                             verb: 'GET'
                           })
    end

    it 'resolves a namespaced controller' do
      result = subject.resolve_route_helper('admin_users_path')
      expect(result).to eq({
                             controller: 'Admin::UsersController',
                             action: 'index',
                             path: '/admin/users',
                             verb: 'GET'
                           })
    end

    %w[
      file image video log download root file_preview image_gallery video_stream log_archive download_archive
    ].each do |name|
      it "resolves the real #{name} named route despite its non-navigation prefix" do
        named_routes[name.to_sym] = posts_index_route

        expect(subject.resolve_route_helper("#{name}_path")).to include(controller: 'PostsController', action: 'index')
        expect(subject.resolve_route_helper("#{name}_url")).to include(controller: 'PostsController', action: 'index')
      end
    end

    it 'returns nil for an unknown route helper' do
      expect(subject.resolve_route_helper('nonexistent_path')).to be_nil
    end

    it 'ignores asset helpers' do
      expect(subject.resolve_route_helper('asset_path')).to be_nil
    end

    it 'ignores image helpers' do
      expect(subject.resolve_route_helper('image_logo_path')).to be_nil
    end

    it 'ignores stylesheet helpers' do
      expect(subject.resolve_route_helper('stylesheet_application_path')).to be_nil
    end

    it 'ignores javascript helpers' do
      expect(subject.resolve_route_helper('javascript_application_path')).to be_nil
    end

    it 'ignores turbo_stream helpers' do
      expect(subject.resolve_route_helper('turbo_stream_path')).to be_nil
    end

    it 'ignores file_path (common false positive)' do
      expect(subject.resolve_route_helper('file_path')).to be_nil
    end

    it 'ignores tmp_path (common false positive)' do
      expect(subject.resolve_route_helper('tmp_path')).to be_nil
    end

    it 'ignores base_url (common false positive)' do
      expect(subject.resolve_route_helper('base_url')).to be_nil
    end

    it 'ignores log_path (common false positive)' do
      expect(subject.resolve_route_helper('log_path')).to be_nil
    end

    it 'ignores root_path (common false positive)' do
      expect(subject.resolve_route_helper('root_path')).to be_nil
    end

    it 'ignores socket_url (common false positive)' do
      expect(subject.resolve_route_helper('socket_url')).to be_nil
    end

    it 'ignores download_path (common false positive)' do
      expect(subject.resolve_route_helper('download_path')).to be_nil
    end
  end

  describe '#build_route_helper_map' do
    it 'builds a map from all named routes' do
      resolver = test_class.new(named_routes)
      map = resolver.instance_variable_get(:@route_helper_map)
      expect(map.keys).to contain_exactly('posts', 'new_post', 'post', 'admin_users')
    end

    it 'loads lazy routes before caching named helpers' do
      lazy_routes = double('LazyRouteSet', named_routes: {})
      allow(lazy_routes).to receive(:routes) do
        allow(lazy_routes).to receive(:named_routes).and_return(named_routes)
        []
      end
      allow(Rails.application).to receive(:routes).and_return(lazy_routes)

      resolver = test_class.new(named_routes)

      expect(resolver.resolve_route_helper('posts_path')).to include(controller: 'PostsController')
    end

    it 'handles missing Rails gracefully' do
      hide_const('Rails')
      resolver = Class.new { include Woods::Extractors::RouteHelperResolver }.new
      resolver.build_route_helper_map
      expect(resolver.resolve_route_helper('posts_path')).to be_nil
    end

    it 'builds the route helper map lazily on first resolve_route_helper call' do
      routes = Rails.application.routes
      expect(routes).to receive(:named_routes).once.and_return(named_routes)

      resolver = Class.new { include Woods::Extractors::RouteHelperResolver }.new
      expect(resolver.instance_variable_get(:@route_helper_map)).to be_nil

      expect(resolver.resolve_route_helper('posts_path')).to include(controller: 'PostsController', action: 'index')
      expect(resolver.resolve_route_helper('new_post_url')).to include(controller: 'PostsController', action: 'new')
    end
  end
end
