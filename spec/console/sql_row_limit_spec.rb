# frozen_string_literal: true

require 'spec_helper'
require 'woods/console/sql_row_limit'

RSpec.describe Woods::Console::SqlRowLimit do
  def cap(sql, dialect: :sqlite, limit: 3, **options)
    described_class.new(sql, limit: limit, dialect: dialect, **options).statement
  end

  it 'preserves the projection and ordering without a derived table' do
    sql = 'SELECT a.id, b.id FROM records a JOIN records b ON a.id = b.id ORDER BY a.id'
    expect(cap(sql)).to eq("#{sql}\nLIMIT 4")
  end

  it 'keeps nested limits and smaller caller limits, and fetches one extra row for larger limits' do
    expect(cap('SELECT * FROM (SELECT id FROM records LIMIT 2) AS r LIMIT 20'))
      .to eq("SELECT * FROM (SELECT id FROM records LIMIT 2) AS r \nLIMIT 4")
    expect(cap('SELECT id FROM records LIMIT 2')).to end_with('LIMIT 2')
    expect(cap('SELECT id FROM records LIMIT 0')).to end_with('LIMIT 0')
    expect(cap('SELECT id FROM records LIMIT 3')).to end_with('LIMIT 3')
  end

  it 'preserves offsets for supported literal forms' do
    expect(cap('SELECT id FROM records LIMIT 20 OFFSET 5')).to end_with('LIMIT 4 OFFSET 5')
    expect(cap('SELECT id FROM records LIMIT 5, 20', dialect: :mysql)).to end_with('LIMIT 4 OFFSET 5')
    expect(cap('SELECT id FROM records OFFSET 5 ROWS LIMIT 20', dialect: :postgres)).to end_with('LIMIT 4 OFFSET 5')
    expect(cap('SELECT id FROM records OFFSET 5', dialect: :postgres)).to end_with('LIMIT 4 OFFSET 5')
    expect(cap('SELECT id FROM records LIMIT ALL', dialect: :postgres)).to end_with('LIMIT 4')
  end

  it 'does not parse literals, identifiers, CTE bodies or comments as outer limit clauses' do
    ["SELECT 'LIMIT 99', 'é', \"LIMIT\" FROM records -- LIMIT 8",
     'WITH r AS (SELECT id FROM records LIMIT 2) SELECT * FROM r',
     'SELECT $$LIMIT 99$$ FROM records /* LIMIT 99 /* nested */ */'].each do |sql|
      expect(cap(sql, dialect: :postgres)).to eq("#{sql}\nLIMIT 4")
    end
    expect(cap("SELECT 'é /* literal */' FROM records /* ignored */ LIMIT /*count*/ 20 --done"))
      .to eq("SELECT 'é /* literal */' FROM records /* ignored */ \nLIMIT 4")
  end

  it 'refuses row-count syntax it cannot rewrite without changing semantics' do
    ['LIMIT -1', 'LIMIT (8)', 'LIMIT 1 + 5', 'FETCH FIRST 5 ROWS ONLY',
     'LIMIT 8 LIMIT 9', 'OFFSET 3', 'LIMIT ALL'].each do |tail|
      expect { cap("SELECT id FROM records #{tail}") }
        .to raise_error(Woods::Console::SqlValidationError, /cannot safely cap/)
    end
  end

  it 'refuses executable comments whose grammar can depend on the server version' do
    ['SELECT id FROM records /*! LIMIT 20 */',
     'SELECT /*! 1 + */ 1 AS total',
     'SELECT /*M! 1 + */ 1 AS total'].each do |sql|
      expect { cap(sql, dialect: :mysql) }
        .to raise_error(Woods::Console::SqlValidationError, /cannot safely cap/)
    end
    expect(cap("SELECT '/*!99999 quoted */' AS note", dialect: :mysql))
      .to eq("SELECT '/*!99999 quoted */' AS note\nLIMIT 4")
  end

  it 'refuses suffixed protected headers without renaming ordinary or literal colon headers' do
    expect { described_class.validate_headers!(%w[id id:1 harmless:1], protected_columns: ['private_note']) }
      .not_to raise_error
    %w[private_note:1 private_note:1:2 PRIVATE_NOTE:2 setting_key:1 setting_value:1].each do |header|
      expect do
        described_class.validate_headers!([header], protected_columns: %w[private_note setting_key setting_value])
      end.to raise_error(Woods::Console::SqlValidationError, /ambiguous protected column names/)
    end
  end

  it 'validates requested caps independently of the MCP schema' do
    [-1, 0, 20_000, '3', 1.5, nil].each do |limit|
      expect { cap('SELECT id FROM records', limit: limit) }
        .to raise_error(Woods::Console::SqlValidationError, /between 1 and 10000/)
    end
  end

  it 'recognizes replacement suffixes and nested suffixes of protected physical names' do
    %w[token:2 token:1:2 token:3276].each do |header|
      expect { described_class.validate_headers!([header], protected_columns: ['token:1']) }
        .to raise_error(Woods::Console::SqlValidationError)
    end
    expect { described_class.validate_headers!(%w[token token:1], protected_columns: ['token:1']) }
      .not_to raise_error
  end

  %i[sqlite postgres mysql].each do |dialect|
    it "refuses unterminated comments in #{dialect} before appending a fetch cap" do
      expect { cap('SELECT id FROM records /*', dialect: dialect) }
        .to raise_error(Woods::Console::SqlValidationError)
      expect(cap("SELECT '/*' FROM records /* closed */ -- trailing", dialect: dialect)).to end_with('LIMIT 4')
    end
  end
end
