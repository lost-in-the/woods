# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'tmpdir'
require 'woods'
require 'woods/mcp/index_reader'
require 'woods/mcp/server'
require 'woods/filename_utils'

RSpec.describe 'Tokenized multi-word, path-aware, centrality-ranked search and pagination (WDS-257)' do
  include Woods::FilenameUtils

  let(:index_dir) { Dir.mktmpdir('woods-tokenized-search') }
  let(:reader) { Woods::MCP::IndexReader.new(index_dir) }

  before { File.write(File.join(index_dir, 'manifest.json'), '{}') }
  after { FileUtils.remove_entry(index_dir) }

  def publish_units(type, rows)
    directory = File.join(index_dir, Woods::MCP::IndexReader::TYPE_TO_DIR.fetch(type))
    FileUtils.mkdir_p(directory)
    entries = rows.map do |identifier, file_path, source|
      unit = {
        identifier: identifier,
        type: type,
        file_path: file_path,
        source_code: source || 'class Placeholder; end',
        metadata: {}
      }
      File.write(File.join(directory, collision_safe_filename(identifier)), JSON.generate(unit))
      { identifier: identifier, type: type, file_path: file_path }.compact
    end
    File.write(File.join(directory, '_index.json'), JSON.generate(entries))
  end

  def publish_graph(reverse:)
    File.write(
      File.join(index_dir, 'dependency_graph.json'),
      JSON.generate(nodes: {}, edges: {}, reverse: reverse)
    )
  end

  def identifiers(result)
    result[:results].map { |row| row[:identifier] }
  end

  describe 'multi-word and segment tokenization' do
    before do
      publish_units('controller', [
                      ['ReportsController', 'app/controllers/reports_controller.rb'],
                      ['Admin::ReportsController', 'app/controllers/admin/reports_controller.rb'],
                      ['Billing::ReportsExportController', 'app/controllers/billing/reports_export_controller.rb']
                    ])
      publish_units('model', [
                      ['Billing::Ledger', 'app/models/billing/ledger.rb'],
                      ['Billing::LedgerEntry', 'app/models/billing/ledger_entry.rb'],
                      ['Report', 'app/models/report.rb']
                    ])
      publish_units('service', [
                      ['LegacyReportHelper', 'app/controllers/legacy_report_helper.rb'],
                      ['OAuth2Client', 'app/services/oauth2_client.rb']
                    ])
    end

    it 'matches whitespace-separated multi-word queries with AND semantics across camelCase and ::' do
      result = reader.search('reports controller', limit: 20)

      expect(identifiers(result)).to include('ReportsController', 'Admin::ReportsController',
                                             'Billing::ReportsExportController')
      expect(identifiers(result)).not_to include('Report', 'Billing::Ledger')
    end

    it 'supports Regexp.escape multi-word queries sent by Woods Map' do
      result = reader.search(Regexp.escape('billing ledger'), limit: 20)

      expect(identifiers(result)).to eq(%w[Billing::Ledger Billing::LedgerEntry])
    end

    it 'matches snake_case queries against camelCase and namespaced identifiers' do
      result = reader.search('billing_ledger', limit: 20)

      expect(identifiers(result)).to eq(%w[Billing::Ledger Billing::LedgerEntry])
    end

    it 'matches camelCase queries across :: boundaries' do
      result = reader.search('BillingLedger', limit: 20)

      expect(identifiers(result)).to eq(%w[Billing::Ledger Billing::LedgerEntry])
    end

    it 'matches acronym/alphanumeric identifiers on multi-word queries' do
      result = reader.search('oauth2 client', limit: 20)

      expect(identifiers(result)).to eq(['OAuth2Client'])
    end

    it 'matches relative file path fragments and marks them as file_path matches' do
      result = reader.search('app/controllers/admin/reports', limit: 20)

      expect(result[:results]).to eq([
                                       { identifier: 'Admin::ReportsController',
                                         type: 'controller',
                                         match_field: 'file_path' }
                                     ])
    end

    it 'ranks all-token identifier matches ahead of path matches' do
      result = reader.search('report controller', limit: 20)
      ids = identifiers(result)

      expect(ids.index('ReportsController')).to be < ids.index('LegacyReportHelper')
      helper_row = result[:results].find { |row| row[:identifier] == 'LegacyReportHelper' }
      expect(helper_row[:match_field]).to eq('file_path')
    end
  end

  describe 'centrality / in-degree tie-breaking' do
    before do
      publish_units('model', [
                      ['Alpha::Ledger', 'app/models/alpha/ledger.rb'],
                      ['Zeta::Ledger', 'app/models/zeta/ledger.rb'],
                      ['LedgerAuditJob', 'app/models/ledger_audit_job.rb'],
                      ['LedgerSummaryService', 'app/models/ledger_summary_service.rb']
                    ])
      publish_graph(reverse: {
                      'Zeta::Ledger' => %w[A B C D E],
                      'Alpha::Ledger' => %w[A],
                      'LedgerSummaryService' => %w[A B C D],
                      'LedgerAuditJob' => []
                    })
    end

    it 'surfaces higher in-degree units first within the same match tier' do
      result = reader.search('Ledger', limit: 20)

      # Both Zeta::Ledger and Alpha::Ledger are tier-1 exact short-name matches;
      # Zeta::Ledger has in-degree 5 vs 1 so it must rank first.
      # Both LedgerSummaryService and LedgerAuditJob are tier-2 prefix matches;
      # LedgerSummaryService has in-degree 4 vs 0 so it ranks ahead of the shorter name.
      expect(identifiers(result)).to eq(%w[Zeta::Ledger Alpha::Ledger LedgerSummaryService LedgerAuditJob])
    end

    it 'preserves exact > prefix > all-token > path tier ordering even when a lower tier has higher in-degree' do
      publish_units('model', [
                      ['Ledger', 'app/models/ledger.rb'],
                      ['LedgerEntry', 'app/models/ledger_entry.rb'],
                      ['BillingLedger', 'app/models/billing_ledger.rb'],
                      ['AccountBook', 'app/models/ledger/account_book.rb']
                    ])
      publish_graph(reverse: {
                      'Ledger' => [],
                      'LedgerEntry' => %w[A],
                      'BillingLedger' => %w[A B C],
                      'AccountBook' => %w[A B C D E F G H]
                    })

      result = reader.search('Ledger', limit: 20)

      expect(identifiers(result)).to eq(%w[Ledger LedgerEntry BillingLedger AccountBook])
    end

    it 'ranks segment-boundary token matches above incidental substring matches regardless of centrality' do
      publish_units('model', [
                      ['BlogPost', 'app/models/blog_post.rb'],
                      ['Compostable', 'app/models/compostable.rb']
                    ])
      publish_graph(reverse: {
                      'BlogPost' => [],
                      'Compostable' => %w[A B C D E F]
                    })

      result = reader.search('post', limit: 10)
      expect(identifiers(result)).to eq(%w[BlogPost Compostable])
    end
  end

  describe 'total match count and offset/limit pagination' do
    before do
      publish_units('model', (1..5).map { |i| ["LedgerItem#{i}", "app/models/ledger_item_#{i}.rb"] })
    end

    it 'returns exact total_matches, offset, and limit metadata and paginates deterministically' do
      page1 = reader.search('LedgerItem', limit: 2, offset: 0)
      page2 = reader.search('LedgerItem', limit: 2, offset: 2)
      page3 = reader.search('LedgerItem', limit: 2, offset: 4)

      expect(identifiers(page1)).to eq(%w[LedgerItem1 LedgerItem2])
      expect(page1).to include(offset: 0, limit: 2, total_matches: 5)
      expect(page1[:completeness]).to eq(
        status: 'partial', reason: 'result_limit', has_more: true, total_matches: 5, matched_lower_bound: 5
      )

      expect(identifiers(page2)).to eq(%w[LedgerItem3 LedgerItem4])
      expect(page2).to include(offset: 2, limit: 2, total_matches: 5)
      expect(page2[:completeness]).to include(status: 'partial', has_more: true, total_matches: 5)

      expect(identifiers(page3)).to eq(%w[LedgerItem5])
      expect(page3).to include(offset: 4, limit: 2, total_matches: 5)
      expect(page3[:completeness]).to eq(
        status: 'complete', reason: 'exhausted', has_more: false, total_matches: 5, matched_lower_bound: 5
      )
      expect(page3).not_to have_key(:partial)
    end

    it 'rejects a negative or non-integer offset' do
      [-1, '2', 1.5].each do |bad|
        expect { reader.search('LedgerItem', offset: bad) }.to raise_error(ArgumentError, /offset/)
      end
    end
  end

  describe 'MCP search tool contract' do
    before do
      Woods.configuration = Woods::Configuration.new
      publish_units('controller', [
                      ['ReportsController', 'app/controllers/reports_controller.rb'],
                      ['Admin::ReportsController', 'app/controllers/admin/reports_controller.rb'],
                      ['Billing::ReportsController', 'app/controllers/billing/reports_controller.rb']
                    ])
      publish_graph(reverse: {
                      'ReportsController' => %w[A B C],
                      'Billing::ReportsController' => %w[A B],
                      'Admin::ReportsController' => []
                    })
    end

    def call_search(format: :json, **arguments)
      server = Woods::MCP::Server.build(index_dir: index_dir, response_format: format, warmup: false)
      meta = {
        'io.modelcontextprotocol/protocolVersion' => '2026-07-28',
        'io.modelcontextprotocol/clientInfo' => { name: 'wds-257-contract', version: '1' },
        'io.modelcontextprotocol/clientCapabilities' => {}
      }
      request = { jsonrpc: '2.0', id: 1, method: 'tools/call',
                  params: { name: 'search', arguments: arguments, _meta: meta } }
      JSON.parse(server.handle_json(JSON.generate(request))).fetch('result')
    end

    it 'supports multi-word queries, centrality ranking, total_matches, and offset/limit over MCP JSON' do
      page1 = call_search(query: 'reports controller', limit: 2, offset: 0)
      data1 = page1.dig('structuredContent', 'data')

      expect(page1['isError']).to be(false)
      expect(data1['results'].map { |r| r['identifier'] }).to eq(%w[ReportsController Billing::ReportsController])
      expect(data1).to include('offset' => 0, 'limit' => 2, 'total_matches' => 3, 'result_count' => 2)
      expect(data1['completeness']).to include('status' => 'partial', 'has_more' => true, 'total_matches' => 3)

      page2 = call_search(query: 'reports controller', limit: 2, offset: 2)
      data2 = page2.dig('structuredContent', 'data')

      expect(data2['results'].map { |r| r['identifier'] }).to eq(['Admin::ReportsController'])
      expect(data2).to include('offset' => 2, 'limit' => 2, 'total_matches' => 3, 'result_count' => 1)
      expect(data2['completeness']).to include('status' => 'complete', 'has_more' => false, 'total_matches' => 3)
    end
  end
end
