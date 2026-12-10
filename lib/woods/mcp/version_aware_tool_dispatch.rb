# frozen_string_literal: true

require 'mcp'
require_relative '../index_file'
require_relative '../update_check'

module Woods
  module MCP
    # Prepended before +MCP::Server+ initialization so that a call to a tool the
    # installed gem does not define produces version-aware, self-healing
    # guidance instead of a bare "Tool not found".
    #
    # An agent following a newer version of the distributed guide skills may try
    # to call a tool that only exists in a later Woods release. The upstream
    # +mcp+ gem raises +RequestHandlerError("Tool not found: X")+ with no seam to
    # customize the message, so we intercept the built server's +call_tool+
    # before the SDK captures its bound handler method and re-raise with the
    # installed version plus an update hint the agent can relay to the user.
    #
    # The genuine tool-not-found case is rewritten that way. An error a tool
    # raised that Woods did not write ({Woods::IndexFile::OwnMessage}) reaches
    # the client as the tool name and the error's class only: the SDK puts the
    # error's message in the response, and before Ruby 3.3 a NoMethodError's
    # message quotes its receiver, which can be a value read from an index
    # file. Every other +RequestHandlerError+ (missing/invalid arguments, a
    # Woods-written error) is re-raised untouched.
    module VersionAwareToolDispatch
      # @param request [Hash] the tools/call params (carries +:name+)
      # @return [MCP::Tool::Response] the tool result
      # @raise [MCP::Server::RequestHandlerError] rewritten for unknown tools
      #   and for errors whose message Woods did not write
      def call_tool(request, **)
        super
      rescue ::MCP::Server::RequestHandlerError => e
        if tool_not_found_error?(e)
          raise ::MCP::Server::RequestHandlerError.new(
            Woods::UpdateCheck.tool_not_found_message(request[:name]),
            request,
            error_type: :invalid_params,
            original_error: e
          )
        end
        if own_message_tool_error?(e) && e.message == "Internal error calling tool #{request[:name]}"
          raise ::MCP::Server::RequestHandlerError.new(
            "Internal error calling tool #{request[:name]}: #{e.original_error.message}",
            request,
            error_type: :internal_error,
            original_error: e.original_error
          ), cause: nil
        end
        raise unless foreign_tool_error?(e)

        report_foreign_error(request[:name], e.original_error)
        raise ::MCP::Server::RequestHandlerError.new(
          "Internal error calling tool #{request[:name]} (#{e.original_error.class})",
          request,
          error_type: :internal_error,
          original_error: e.original_error
        ), cause: nil
      end

      private

      def own_message_tool_error?(error)
        error.error_type == :internal_error && error.original_error.is_a?(Woods::IndexFile::OwnMessage)
      end

      GEM_ROOT = File.expand_path('../../..', __dir__)
      private_constant :GEM_ROOT

      # One stderr line for the operator, who otherwise gets no trace of the
      # failure: the tool, the error's class and the first frame inside
      # lib/woods, as a path relative to the gem root and a line number.
      def report_foreign_error(tool, error)
        frame = Array(error.backtrace_locations).find do |location|
          location.absolute_path.to_s.start_with?(File.join(GEM_ROOT, 'lib', 'woods', ''))
        end
        where = frame ? " at #{frame.absolute_path.delete_prefix("#{GEM_ROOT}/")}:#{frame.lineno}" : ''
        warn "[woods-mcp] tool #{tool} failed: #{error.class}#{where}"
      end

      # The SDK wraps whatever a tool raised in an internal error carrying the
      # original; its message is Woods' own only when marked so.
      def foreign_tool_error?(error)
        error.error_type == :internal_error && error.original_error &&
          !error.original_error.is_a?(Woods::IndexFile::OwnMessage)
      end

      # The gem raises exactly this shape for an unregistered tool name.
      def tool_not_found_error?(error)
        error.error_type == :invalid_params && error.message.to_s.start_with?('Tool not found:')
      end
    end

    # MCP 0.23 captures method(:call_tool) during initialization. The override
    # must already exist then; a later singleton prepend misses that handler.
    class VersionAwareServer < ::MCP::Server
      prepend VersionAwareToolDispatch
    end
  end
end
