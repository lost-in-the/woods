# frozen_string_literal: true

require 'set'
require 'woods/console/sql_table_scanner'

# @see Woods
module Woods
  class Error < StandardError; end unless defined?(Woods::Error)

  module Console
    class TableGateError < Woods::Error; end

    # Layer 1 of the Console defense-in-depth stack: rejects requests touching
    # blocked tables. SQL parsing is delegated to {SqlTableScanner}; this class
    # handles permission enforcement only. Raises {TableGateError} on violations.
    class TableGate
      # Non-removable database system catalogs and metadata tables that can
      # leak column value statistics (pg_stats MCVs), active query text
      # (pg_stat_activity), password hashes (pg_shadow/mysql.user), or internal
      # engine configuration even when operator blocked_tables is empty.
      SYSTEM_CATALOG_SCHEMAS = %w[
        pg_catalog information_schema performance_schema mysql sys
      ].to_set.freeze

      SYSTEM_CATALOG_TABLES = %w[
        pg_shadow pg_authid pg_auth_members pg_roles pg_user
        pg_settings pg_file_settings pg_hba_file_rules
        pg_stat_activity pg_stat_replication pg_stat_ssl
        pg_stats pg_stats_ext pg_stats_ext_exprs pg_statistic pg_statistic_ext_data
        pg_largeobject pg_largeobject_metadata pg_user_mappings pg_foreign_server
        sqlite_master sqlite_schema sqlite_temp_master sqlite_temp_schema
        sqlite_dbpage sqlite_dbptr sqlite_stmt dbstat
      ].to_set.freeze

      # @param blocked_tables [Array<String>] case-insensitive; bare names match every schema.
      # @param model_tables [Hash{String=>String}] model => table.
      # @param model_reflections [Hash{String=>Hash{String=>String}}] model => assoc => table.
      def initialize(blocked_tables:, model_tables:, model_reflections: {})
        @blocked_bare = Set.new
        @blocked_qualified = Set.new
        Array(blocked_tables).each do |entry|
          name = entry.to_s.downcase
          next if name.empty?

          name.include?('.') ? @blocked_qualified << name : @blocked_bare << name
        end
        @model_tables = model_tables || {}
        @model_reflections = model_reflections || {}
      end

      def active? = !(@blocked_bare.empty? && @blocked_qualified.empty?)

      def check_sql!(sql, dialect: nil, mysql_modes: nil)
        return unless sql&.length&.positive?

        SqlTableScanner.identifiers_in(sql, dialect: dialect, mysql_modes: mysql_modes).each do |raw|
          check_table!(raw)
        end
      end

      def check_model!(model_name)
        return unless active?

        table = @model_tables[model_name.to_s]
        check_table!(table) unless table.nil?
      end

      def check_table!(table_name)
        return if table_name.nil? || table_name.to_s.empty?
        raise TableGateError, system_catalog_message(table_name) if system_catalog?(table_name)
        return unless active?
        raise TableGateError, reject_message(table_name) if blocked?(table_name)
      end

      def check_joins!(model_name, joins) # rubocop:disable Metrics/CyclomaticComplexity
        return unless active? && joins && Array(joins).any?

        reflections = @model_reflections[model_name.to_s]
        return unless reflections

        Array(joins).each do |join|
          table = reflections[join.to_s]
          raise TableGateError, reject_message(table) if table && blocked?(table)
        end
      end

      def check_association!(model_name, association)
        return unless active? && association

        reflections = @model_reflections[model_name.to_s]
        return unless reflections

        table = reflections[association.to_s]
        raise TableGateError, reject_message(table) if table && blocked?(table)
      end

      private

      def blocked?(raw)
        name = raw.to_s.downcase
        parts = name.split('.')
        schema_table = parts.length >= 2 ? parts.last(2).join('.') : name
        @blocked_qualified.include?(name) ||
          @blocked_qualified.include?(schema_table) ||
          @blocked_bare.include?(parts.last.to_s)
      end

      def system_catalog?(raw)
        parts = raw.to_s.downcase.split('.')
        table = parts.last.to_s
        schemas = parts[0...-1]
        schemas.any? { |s| SYSTEM_CATALOG_SCHEMAS.include?(s) } ||
          SYSTEM_CATALOG_TABLES.include?(table) ||
          table.start_with?('pragma_', 'sqlite_')
      end

      def system_catalog_message(name)
        "Rejected: system catalog table '#{name}' cannot be queried through Console MCP."
      end

      def strip_schema(raw) = raw.to_s.split('.').last.to_s

      def reject_message(name)
        "Rejected: table '#{name}' is on console_blocked_tables. " \
          'This tool is gated in Console MCP configuration.'
      end
    end
  end
end
