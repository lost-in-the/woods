# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'tmpdir'
require 'woods'
require 'woods/mcp/server'

RSpec.describe 'MCP search completeness contract' do
  let(:directory) { Dir.mktmpdir('woods-search-contract') }

  before do
    FileUtils.cp_r(File.join(File.expand_path('../fixtures/woods', __dir__), '.'), directory)
    Woods.configuration = Woods::Configuration.new
  end
  after { FileUtils.remove_entry(directory) }

  def call_search(format: :json, **arguments)
    server = Woods::MCP::Server.build(index_dir: directory, response_format: format, warmup: false)
    meta = {
      'io.modelcontextprotocol/protocolVersion' => '2026-07-28',
      'io.modelcontextprotocol/clientInfo' => { name: 'completeness-contract', version: '1' },
      'io.modelcontextprotocol/clientCapabilities' => {}
    }
    request = { jsonrpc: '2.0', id: 1, method: 'tools/call',
                params: { name: 'search', arguments: arguments, _meta: meta } }
    JSON.parse(server.handle_json(JSON.generate(request))).fetch('result')
  end

  it 'retains existing JSON fields and reports exact total_matches for paginated identifier searches' do
    result = call_search(query: '.', limit: 2)
    payload = result.dig('structuredContent', 'data')

    expect(result['isError']).to be(false)
    expect(payload).to include('query' => '.', 'result_count' => 2, 'offset' => 0, 'limit' => 2,
                               'total_matches' => 9, 'partial' => true)
    expect(payload['results'].size).to eq(2)
    expect(payload['completeness']).to eq('status' => 'partial', 'reason' => 'result_limit', 'has_more' => true,
                                          'total_matches' => 9, 'matched_lower_bound' => 9)
    expect(payload['hint']).to include('Narrow')
  end

  it 'keeps total_matches unknown when a deep-field search stops at result_limit' do
    result = call_search(query: '.', fields: ['source_code'], limit: 2)
    payload = result.dig('structuredContent', 'data')

    expect(result['isError']).to be(false)
    expect(payload).to include('result_count' => 2, 'total_matches' => nil, 'partial' => true)
    expect(payload['completeness']).to eq('status' => 'partial', 'reason' => 'result_limit', 'has_more' => true,
                                          'total_matches' => nil, 'matched_lower_bound' => 3)
  end

  it 'reports an exact-limit exhausted result as complete through the wire' do
    payload = call_search(query: '.', types: ['model'], limit: 2).dig('structuredContent', 'data')

    expect(payload['completeness']).to include('status' => 'complete', 'reason' => 'exhausted',
                                               'has_more' => false, 'total_matches' => 2)
    expect(payload).not_to have_key('partial')
  end

  %i[markdown plain claude].each do |format|
    it "reports truncation and exact identifier totals in #{format} without presenting returned count as exhaustive" do
      text = call_search(format: format, query: '.', limit: 2).dig('structuredContent', 'text')

      expect(text).to include('2 results returned', 'partial (result_limit)', 'More matches: yes',
                              'total matches: 9', 'matched lower bound: 9', 'Narrow')
    end

    it "reports unknown total on deep-field result_limit truncation in #{format}" do
      text = call_search(format: format, query: '.', fields: ['source_code'], limit: 2)
             .dig('structuredContent', 'text')

      expect(text).to include('2 results returned', 'partial (result_limit)', 'More matches: yes',
                              'total matches: unknown', 'matched lower bound: 3', 'Narrow')
    end

    it "reports exact totals when exhausted in #{format}" do
      text = call_search(format: format, query: '.', types: ['model'], limit: 2).dig('structuredContent', 'text')

      expect(text).to include('complete (exhausted) over indexed units', 'More matches: no', 'total matches: 2')
    end
  end

  context 'when extraction skipped files' do
    before do
      File.write(
        File.join(directory, 'skipped_files.json'),
        JSON.generate({
                        'total' => 3,
                        'counts' => { 'parse_error' => 3 },
                        'files' => [
                          { 'path' => 'app/view_models/broken.rb', 'reason' => 'parse_error' }
                        ]
                      })
      )
    end

    it 'discloses skipped_files_count on complete zero-result searches in JSON' do
      empty_payload = call_search(query: 'zz_definitely_missing_xyz').dig('structuredContent', 'data')
      matched_payload = call_search(query: 'Post').dig('structuredContent', 'data')

      expect(empty_payload['result_count']).to eq(0)
      expect(empty_payload['skipped_files_count']).to eq(3)
      expect(matched_payload).not_to have_key('skipped_files_count')
    end

    %i[markdown plain claude].each do |format|
      it "notes skipped extraction files on complete zero-result searches in #{format}" do
        text = call_search(format: format, query: 'zz_definitely_missing_xyz').dig('structuredContent', 'text')

        expect(text).to include('complete (exhausted) over indexed units')
        expect(text).to include(
          '3 files skipped during extraction (see woods_status); completeness covers indexed units only.'
        )
      end
    end
  end

  it 'preserves corrupt-artifact errors and marks completeness unknown' do
    File.write(File.join(directory, 'models', '_index.json'), '{broken')

    result = call_search(query: '.', limit: 2)

    expect(result['isError']).to be(true)
    expect(result['_meta']).to include('error_code' => 'corrupt_artifact', 'tool' => 'search')
    expect(result.dig('_meta', 'completeness')).to include('status' => 'unknown',
                                                           'reason' => 'unreadable_or_corrupt_source',
                                                           'has_more' => nil, 'total_matches' => nil)
    expect(result.dig('structuredContent', 'text')).to include('Search completeness: unknown')
    expect(result['structuredContent']).not_to have_key('data')
  end

  %i[json markdown plain claude].each do |format|
    it "keeps additional-match knowledge unknown at a scan cutoff in #{format}" do
      previous = ENV.fetch('WOODS_SEARCH_MAX_SCAN', nil)
      ENV['WOODS_SEARCH_MAX_SCAN'] = '1'
      result = call_search(format: format, query: 'has_many', fields: ['source_code'], types: ['model'], limit: 1)

      if format == :json
        expect(result.dig('structuredContent', 'data', 'completeness'))
          .to include('reason' => 'scan_budget', 'has_more' => nil, 'total_matches' => nil, 'matched_lower_bound' => 1)
      else
        expect(result.dig('structuredContent', 'text'))
          .to include('partial (scan_budget)', 'More matches: unknown', 'total matches: unknown',
                      'matched lower bound: 1')
      end
    ensure
      ENV['WOODS_SEARCH_MAX_SCAN'] = previous
    end

    it "reports scanned and total units and that zero results is not absence at a scan cutoff in #{format}" do
      previous = ENV.fetch('WOODS_SEARCH_MAX_SCAN', nil)
      ENV['WOODS_SEARCH_MAX_SCAN'] = '1'
      result = call_search(format: format, query: 'zz_absent_token', fields: ['source_code'], types: ['model'])

      if format == :json
        payload = result.dig('structuredContent', 'data')
        expect(payload['completeness']).to include('status' => 'partial', 'reason' => 'scan_budget',
                                                   'matched_lower_bound' => 0)
        expect(payload['scan']).to include('scanned_units' => 1, 'total_units' => 2)
        expect(payload['hint']).to include('NOT evidence of absence', 'WOODS_SEARCH_MAX_SCAN')
      else
        expect(result.dig('structuredContent', 'text'))
          .to include('read 1 of 2', 'NOT evidence of absence', 'WOODS_SEARCH_MAX_SCAN')
      end
    ensure
      ENV['WOODS_SEARCH_MAX_SCAN'] = previous
    end
  end
end
