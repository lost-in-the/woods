# frozen_string_literal: true

require 'spec_helper'
require 'timeout'
require 'woods/extractors/schema_reads'

RSpec.describe Woods::Extractors::SchemaReads do
  subject(:reads) { described_class.new }

  it 'isolates tables and pools even if role and shard pools use the same configuration name' do
    pool_class = Struct.new(:configuration)
    writer, reader, shard = Array.new(3) { pool_class.new('primary') }

    reads.for_table(writer, 'invoices').fetch(:indexes) { [:writer_index] }
    reads.for_table(reader, 'invoices').fetch(:indexes) { [:reader_index] }
    reads.for_table(shard, 'invoices').fetch(:indexes) { [:shard_index] }
    reads.for_table(writer, 'accounts').fetch(:indexes) { [:account_index] }

    expect(reads.for_table(writer, 'invoices').snapshot).to eq(indexes: [:writer_index])
    expect(reads.for_table(reader, 'invoices').snapshot).to eq(indexes: [:reader_index])
    expect(reads.for_table(shard, 'invoices').snapshot).to eq(indexes: [:shard_index])
    expect(reads.for_table(writer, 'accounts').snapshot).to eq(indexes: [:account_index])
  end

  it 'keeps a successful empty result and retries an exception or a nil read' do
    table = reads.for_table(Object.new, 'invoices')
    expect(table.fetch(:indexes) { [] }).to eq([])
    expect { table.fetch(:foreign_keys) { raise 'temporarily unavailable' } }
      .to raise_error(RuntimeError, 'temporarily unavailable')
    connection = double('Connection', foreign_keys: nil)
    expect(table.fetch(:foreign_keys) { connection.foreign_keys }).to be_nil
    expect(table.snapshot).to eq(indexes: [])
    expect(table.fetch(:foreign_keys) { [:account_key] }).to eq([:account_key])
    expect(table.fetch(:indexes) { [:unexpected] }).to eq([])
  end

  it 'shares an overlapping read while letting a different table read independently' do
    pool = Object.new
    table = reads.for_table(pool, 'invoices')
    entered = Queue.new
    finish = Queue.new
    first = Thread.new do
      table.fetch(:foreign_keys) do
        entered << true
        finish.pop
        [:account_key]
      end
    end

    second = nil
    Timeout.timeout(5) do
      entered.pop
      second = Thread.new { table.fetch(:foreign_keys) { [:duplicate_read] } }
      expect(reads.for_table(pool, 'accounts').fetch(:foreign_keys) { [] }).to eq([])
      finish << true
      expect(first.value).to eq([:account_key])
      expect(second.value).to eq([:account_key])
    end
  ensure
    [first, second].compact.each { |thread| thread.kill if thread.alive? }
  end
end
