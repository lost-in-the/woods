# frozen_string_literal: true

require 'spec_helper'
require 'json'
require 'open3'

RSpec.describe 'Console response budgets against a real database', :live_backends do
  before { skip 'set WOODS_RUN_LIVE_BACKENDS=1' unless ENV['WOODS_RUN_LIVE_BACKENDS'] == '1' }

  it 'caps SQL rows and bounds default-surface cells and collections through dispatch' do
    root = File.expand_path('../..', __dir__)
    probe = File.join(__dir__, 'support/response_budget_probe.rb')
    out, err, status = Open3.capture3(RbConfig.ruby, '-Ilib', probe, chdir: root)
    expect(status).to be_success, err
    result = JSON.parse(out.lines.last)
    expect(result.fetch('checks')).to include(
      'duplicate_column_join_and_eav_identity', 'default_and_explicit_sql_caps_explain', 'ten_wide_sample_calls',
      'default_surface_wide_values', 'aggregate_wide_cell', 'large_collection_refusal'
    )
    expect(result.fetch('adapter')).to eq(ENV['WOODS_CONSOLE_EXPECT_ADAPTER']) if ENV['WOODS_CONSOLE_EXPECT_ADAPTER']
    expect(result.fetch('repetitions').size).to eq(10)
    expect(result.fetch('repetitions').map { |row| row.fetch('tool_bytes') }.max).to be < 10_000
  end
end
