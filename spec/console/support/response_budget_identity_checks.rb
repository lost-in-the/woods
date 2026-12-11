# frozen_string_literal: true

# Fictional protected data; exercises the complete dispatch/redaction path.
module ResponseBudgetIdentityChecks
  def duplicate_headers # rubocop:disable Metrics/MethodLength,Metrics/AbcSize
    previous = @server
    ConsoleBudgetRecord.create!(body: 'public control', private_note: 'fictional-private-column',
                                setting_key: 'private', setting_value: 'fictional-private-setting')
    table = 'woods_console_budget_records'
    statements = [
      "SELECT a.private_note, a.private_note FROM #{table} a",
      "SELECT * FROM #{table} a JOIN #{table} b ON a.id = b.id",
      "SELECT a.setting_key, a.setting_value, a.setting_key, a.setting_value FROM #{table} a"
    ]
    statements.each_with_index do |sql, index|
      @server = identity_server(eav: index == 2)
      [nil, 1].each do |limit|
        args = { sql: sql }
        args[:limit] = limit if limit
        result = dispatch('sql', args)
        assert(result['isError'] == false, "duplicate-header SQL refused: #{result.inspect}")
        text = result.fetch('content').first.fetch('text')
        marker = index == 2 ? 'fictional-private-setting' : 'fictional-private-column'
        assert(!text.include?(marker), 'duplicate-header redaction lost identity')
        assert(text.include?('[REDACTED]'), 'protected duplicate cells not masked')
      end
    end
    derived_header_controls(table)
    ordinal_controls(table)
    @checks << 'duplicate_column_join_and_eav_identity'
  ensure
    @server = previous
    ConsoleBudgetRecord.delete_all
  end

  def ordinal_controls(table)
    @server = identity_server(eav: false)
    ["SELECT * FROM #{table} ORDER BY 3", "SELECT *, body, body FROM #{table} ORDER BY 3"].each do |sql|
      result = dispatch('sql', sql: sql)
      assert(result['isError'] == true, 'unresolved star ordinal accepted')
      assert(result['content'].first['text'].include?('positional'), 'wrong ordinal refusal')
    end
    result = dispatch('sql', sql: "SELECT id, body FROM #{table} ORDER BY 2")
    assert(result['isError'] == false, 'public ordinal refused')
  end

  def derived_header_controls(table)
    return unless @connection.adapter_name == 'SQLite'

    @server = identity_server(eav: false)
    sql = "SELECT * FROM (SELECT * FROM #{table} a JOIN #{table} b ON a.id = b.id) AS derived"
    result = dispatch('sql', sql: sql)
    assert(result['isError'] == true, 'ambiguous derived headers accepted')
    assert(result['content'].first['text'].include?('ambiguous protected column names'), 'wrong identity refusal')
    assert(!JSON.generate(result).include?('fictional-private-'), 'derived refusal exposed a value')
    @server = identity_server(eav: true)
    sql = "SELECT * FROM (SELECT setting_key, setting_value, setting_key, setting_value FROM #{table}) AS derived"
    result = dispatch('sql', sql: sql)
    assert(result['isError'] == true, 'ambiguous derived EAV headers accepted')
    assert(!JSON.generate(result).include?('fictional-private-'), 'derived EAV refusal exposed a value')
  end

  def identity_server(eav:)
    patterns = [{ key_column: 'setting_key', value_column: 'setting_value', sensitive_keys: ['private'] }]
    Woods::Console::Server.build_embedded(
      model_validator: Woods::Console::ModelValidator.new(
        registry: { 'ConsoleBudgetRecord' => ConsoleBudgetRecord.column_names },
        table_names: { 'ConsoleBudgetRecord' => ConsoleBudgetRecord.table_name }
      ), safe_context: Woods::Console::SafeContext.new(pool: ActiveRecord::Base.connection_pool),
      read_tools_enabled: true, sql_enabled: true,
      model_tables: { 'ConsoleBudgetRecord' => ConsoleBudgetRecord.table_name },
      redacted_columns: ['private_note'],
      redacted_key_values: eav ? patterns : []
    )
  end
end
