# frozen_string_literal: true

require 'spec_helper'
require 'json'
require 'open3'

RSpec.describe 'Console transaction isolation against a real database', :live_backends do
  before { skip 'set WOODS_RUN_LIVE_BACKENDS=1' unless ENV['WOODS_RUN_LIVE_BACKENDS'] == '1' }

  it 'rolls back only Console work through dispatch and authenticated Rack' do
    root = File.expand_path('../..', __dir__)
    probe = File.join(__dir__, 'support/transaction_isolation_probe.rb')
    out, err, status = Open3.capture3(RbConfig.ruby, '-Ilib', probe, chdir: root)

    expect(status).to be_success, err
    result = JSON.parse(out.lines.last)
    if ENV['WOODS_CONSOLE_EXPECT_ADAPTER']
      expect(result.fetch('adapter')).to eq(ENV.fetch('WOODS_CONSOLE_EXPECT_ADAPTER'))
    end
    if result.fetch('adapter') == 'SQLite'
      expect(result.fetch('skipped')).to include('timeout_restoration: SQLite has no statement timeout')
      expect(result.fetch('checks')).not_to include('timeout_restoration')
    else
      expect(result.fetch('checks')).to include('timeout_restoration')
      expect(result.fetch('skipped')).to be_empty
    end
    expect(result.fetch('checks')).not_to be_empty
    expect(result.fetch('failures')).to eq([]), result.to_json
    expect(result.fetch('checks')).to include(
      'dispatch_find_ambient', 'dispatch_sample_ambient', 'rack_ambient',
      'outer_work', 'non_joinable_fixture', 'concurrent_leases', 'error_recovery'
    )
  end
end
