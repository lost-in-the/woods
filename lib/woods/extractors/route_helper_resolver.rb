# frozen_string_literal: true

module Woods
  module Extractors
    # Shared module for resolving named route helpers to controller#action targets.
    #
    # Builds an inverse lookup from `Rails.application.routes.named_routes`,
    # mapping route helper names (e.g., "new_post") to their controller and action.
    # Include this module and call {#build_route_helper_map} in your initializer.
    #
    # @example
    #   class MyExtractor
    #     include RouteHelperResolver
    #
    #     def initialize
    #       build_route_helper_map
    #     end
    #
    #     def find_target(source)
    #       resolve_route_helper("posts_path")
    #       #=> { controller: "PostsController", action: "index", path: "/posts", verb: "GET" }
    #     end
    #   end
    #
    module RouteHelperResolver
      Context = Struct.new(:maps, :lock)
      THREAD_KEY = :woods_route_helper_maps_context
      private_constant :Context, :THREAD_KEY

      # Active run context for the current thread, or nil outside {.with_shared_map}.
      #
      # @return [Context, nil]
      def self.current
        Thread.current[THREAD_KEY]
      end

      # Bind a worker thread to its parent run's route-helper map context.
      #
      # @param context [Context, nil]
      # @yieldreturn the block's value
      def self.with_context(context)
        return yield unless context

        previous = Thread.current[THREAD_KEY]
        Thread.current[THREAD_KEY] = context
        yield
      ensure
        Thread.current[THREAD_KEY] = previous
      end

      # Share one built route-helper map across extractors for the duration of
      # a single extraction run (and across forked workers via copy-on-write).
      # Outside a run every extractor builds its own map as before.
      def self.with_shared_map
        return yield if current

        Thread.current[THREAD_KEY] = Context.new({}.compare_by_identity, Mutex.new)
        begin
          yield
        ensure
          Thread.current[THREAD_KEY] = nil
        end
      end

      # @param routes [Object] Rails route set
      # @yieldreturn [Hash] freshly built map when absent from the run cache
      # @return [Hash]
      def self.fetch_shared_map(routes)
        context = current
        return yield unless context

        context.lock.synchronize { context.maps[routes] ||= yield.freeze }
      end

      # Build the route helper lookup map from Rails named routes.
      # Called lazily on first {#resolve_route_helper} call, or eagerly by callers
      # that pre-warm the shared map before spawning worker processes.
      #
      # Resilient to partial test doubles: any exception raised while
      # traversing Rails routes (unstubbed `application` on a double,
      # missing `named_routes`, etc.) is swallowed and leaves the map
      # empty — extractors omit unresolved navigation dependencies.
      def build_route_helper_map
        @route_helper_map = {}
        return unless defined?(Rails)

        routes = safe_rails_application_routes
        return unless routes

        @route_helper_map = RouteHelperResolver.fetch_shared_map(routes) { compute_route_helper_map(routes) }
      rescue StandardError
        # Leave @route_helper_map empty — navigation-edge extractors omit
        # helpers whose controller/action cannot be resolved.
        @route_helper_map = {}
      end

      def compute_route_helper_map(routes)
        map = {}
        # Rails lazy route sets do not load when named_routes is read. Use the
        # runtime route collection reader before caching helpers, just as the
        # route extractor does. Older route sets and partial doubles still work.
        routes.routes if routes.respond_to?(:routes)

        routes.named_routes.each do |name, route|
          controller = route.defaults[:controller]
          action = route.defaults[:action]
          next unless controller && action

          map[name.to_s] = {
            controller: "#{controller.camelize}Controller",
            action: action,
            path: route.path.spec.to_s.gsub('(.:format)', ''),
            verb: extract_route_verb(route)
          }
        end
        map
      end
      private :compute_route_helper_map

      # True when Rails.application.routes is reachable. Probing via
      # `respond_to?` first so partial RSpec doubles that haven't
      # stubbed `.application` don't raise MockExpectationError (which
      # descends from Exception, not StandardError — `rescue StandardError`
      # would not catch it).
      def safe_rails_application_routes
        return nil unless Rails.respond_to?(:application)

        app = Rails.application
        return nil unless app.respond_to?(:routes)

        app.routes
      rescue StandardError
        nil
      end

      # Resolve a _path/_url helper to its controller#action target.
      #
      # @param helper_name [String] e.g., "new_post_path", "users_url"
      # @return [Hash, nil] { controller:, action:, path:, verb: } or nil if unresolvable
      def resolve_route_helper(helper_name)
        build_route_helper_map unless @route_helper_map
        base = helper_name.sub(/_(path|url)\z/, '')
        # A real named route is authoritative even when its name resembles
        # a filesystem or asset helper. Unresolved names still produce no edge.
        @route_helper_map&.[](base)
      end

      # One published route helper reference (woods#795): the helper as
      # written, the named route and what it dispatches to.
      #
      # @param helper [String] e.g. "edit_post_path"
      # @param resolved [Hash] from {#resolve_route_helper}
      # @param via [Symbol, String] :link_to, :redirect_to or :form_action
      # @return [Hash] helper, route_name, controller, action, verb, path, via
      def route_helper_reference(helper, resolved, via)
        { helper: helper, route_name: helper.sub(/_(path|url)\z/, ''), controller: resolved[:controller],
          action: resolved[:action].to_s, verb: resolved[:verb], path: resolved[:path], via: via.to_s }
      end

      # @param references [Array<Hash>]
      # @return [Array<Hash>] unique references ordered by helper, then via
      def collate_route_helper_references(references)
        references.uniq.sort_by { |reference| [reference[:helper], reference[:via]] }
      end

      private

      # Extract the HTTP verb from a route.
      #
      # @param route [ActionDispatch::Journey::Route] The route object
      # @return [String] HTTP verb (GET, POST, etc.)
      def extract_route_verb(route)
        if route.respond_to?(:verb) && route.verb.is_a?(String)
          route.verb
        elsif route.respond_to?(:verb)
          route.verb.to_s.gsub(/[^A-Z|]/, '')
        else
          'GET'
        end
      end
    end
  end
end
