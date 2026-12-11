# frozen_string_literal: true

require 'json'
require_relative 'error'
require_relative '../mcp/served_identity'

module Woods
  module AgentConfiguration
    # Which {Launcher} form a plan writes. A project configuration is
    # committed and shared, so a new one is relative; user scope names one
    # machine's paths and is always absolute. An existing installation keeps
    # the form it was written in (a receipt from before forms were recorded
    # counts as absolute) until an explicit `--entry-form` changes it.
    module EntryForm
      module_function

      # @param layout [Layout]
      # @param requested [String, nil] `--entry-form`
      # @return [Array(String, String)] the form, and a note when the default
      #   could not be relative
      def choose(layout, requested)
        if layout.scope == 'user'
          if requested == 'relative'
            raise Conflict, 'A relative entry is for project scope only: user scope names this machine\'s paths'
          end

          return ['absolute', nil]
        end
        return [requested, nil] if requested

        recorded = recorded_form(layout)
        if recorded == 'absolute'
          return ['absolute', 'This installation uses the absolute form, which names this machine\'s paths; ' \
                              '`update --entry-form relative` rewrites it path-free']
        end
        return [recorded, nil] if recorded
        return ['relative', nil] if Woods::MCP::ServedIdentity.checkout_root(layout.root)

        ['absolute', "#{layout.root} is not inside a git checkout, so the entry names absolute paths; " \
                     'rerun with --entry-form relative once it is in one']
      end

      MAX_RECEIPT_BYTES = 1_048_576
      private_constant :MAX_RECEIPT_BYTES

      # @return [String, nil] the form an existing installation was written in
      def recorded_form(layout)
        raw = read_receipt_bytes(layout.receipt_path.to_s)
        return nil unless raw

        receipt = JSON.parse(raw)
        intent = receipt.is_a?(Hash) ? receipt['intent'] : nil
        form = intent.is_a?(Hash) ? intent['entry_form'] : nil
        Launcher::FORMS.include?(form) ? form : 'absolute'
      rescue JSON::ParserError, SystemCallError, IOError, EncodingError
        nil
      end

      def read_receipt_bytes(path)
        flags = File::RDONLY | File::NONBLOCK
        flags |= File::NOFOLLOW if defined?(File::NOFOLLOW)
        File.open(path, flags) do |file|
          return nil unless file.stat.file?

          bytes = file.binmode.read(MAX_RECEIPT_BYTES + 1)
          return nil if bytes.nil? || bytes.bytesize > MAX_RECEIPT_BYTES

          bytes.force_encoding(Encoding::UTF_8)
        end
      end
      private :read_receipt_bytes
    end
  end
end
