# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'woods/extractors/model_unit_memo'

RSpec.describe Woods::Extractors::ModelUnitMemo do
  include_context 'isolated Woods runtime'

  around do |example|
    Dir.mktmpdir('woods-model-memo') do |dir|
      @dir = Pathname.new(dir)
      example.run
    end
  end

  let(:output_dir) { @dir.join('index').tap(&:mkpath) }

  before do
    allow(Woods::ModelNameCache).to receive(:model_names).and_return(%w[Account Post User])
  end

  def sample_unit(identifier: 'Post', file_path: '/app/app/models/post.rb')
    Woods::ExtractedUnit.new(type: :model, identifier: identifier, file_path: file_path).tap do |u|
      u.namespace = 'Blog'
      u.source_code = "class Blog::Post < ApplicationRecord\nend\n"
      u.metadata = {
        table_name: 'posts',
        columns: [{ 'name' => 'id', 'type' => 'integer', 'null' => false, 'default' => nil }],
        callbacks: [{ type: :before, event: :save, filter: 'normalize_title' }],
        enums: { 'status' => { 'draft' => 0, 'published' => 1 } },
        literal_marker: { '__w_sym__' => 'not-a-symbol' }
      }
      u.dependencies = [{ type: :model, target: 'User', via: :belongs_to }]
      u.chunks = [{ chunk_type: :summary, identifier: "#{identifier}:summary", content: 'Post summary' }]
    end
  end

  it 'round-trips symbol keys, string keys, symbol values, and marker-like string keys losslessly' do
    memo = described_class.load(output_dir)
    unit = sample_unit
    digest = described_class.digest_inputs(%w[Post v1])

    expect(memo.store('Post', digest, unit)).to be(true)
    expect(memo.save).to be(true)

    reloaded = described_class.load(output_dir)
    cached = reloaded.fetch('Post', digest, file_path: '/new/app/models/post.rb')

    expect(cached).to be_a(Woods::ExtractedUnit)
    expect(cached.type).to eq(:model)
    expect(cached.identifier).to eq('Post')
    expect(cached.file_path).to eq('/new/app/models/post.rb')
    expect(cached.namespace).to eq('Blog')
    expect(cached.source_code).to eq(unit.source_code)
    expect(cached.metadata).to eq(unit.metadata)
    expect(cached.metadata[:columns].first.keys).to eq(%w[name type null default])
    expect(cached.metadata[:literal_marker]).to eq({ '__w_sym__' => 'not-a-symbol' })
    expect(cached.dependencies).to eq(unit.dependencies)
    expect(cached.chunks).to eq(unit.chunks)
    expect(reloaded.hits).to eq(1)
    expect(reloaded.misses).to eq(0)
    expect(reloaded.save).to be(false)
  end

  it 'misses when a model digest changes and prunes deleted models on save' do
    memo = described_class.load(output_dir)
    d1 = described_class.digest_inputs(%w[Post v1])
    d2 = described_class.digest_inputs(%w[Comment v1])
    memo.store('Post', d1, sample_unit(identifier: 'Post'))
    memo.store('Comment', d2, sample_unit(identifier: 'Comment'))
    expect(memo.save).to be(true)

    reloaded = described_class.load(output_dir)
    expect(reloaded.fetch('Post', described_class.digest_inputs(%w[Post v2]), file_path: '/a.rb')).to be_nil
    expect(reloaded.misses).to eq(1)
    reloaded.store('Post', described_class.digest_inputs(%w[Post v2]), sample_unit(identifier: 'Post'))
    expect(reloaded.save).to be(true)

    after_prune = described_class.load(output_dir)
    expect(after_prune.fetch('Comment', d2, file_path: '/b.rb')).to be_nil
  end

  it 'invalidates the entire memo when ModelNameCache.model_names changes' do
    memo = described_class.load(output_dir)
    digest = described_class.digest_inputs(%w[Post v1])
    memo.store('Post', digest, sample_unit)
    memo.save

    allow(Woods::ModelNameCache).to receive(:model_names).and_return(%w[Account Invoice Post User])
    reloaded = described_class.load(output_dir)
    expect(reloaded.fetch('Post', digest, file_path: '/a.rb')).to be_nil
  end

  it 'fails open on corrupt JSON without raising' do
    cache_dir = output_dir.join('.cache').tap(&:mkpath)
    File.write(cache_dir.join('model_unit_memo.json'), '{not valid json')

    memo = described_class.load(output_dir)
    expect(memo.fetch('Post', 'abc', file_path: '/a.rb')).to be_nil
  end

  it 'refuses to read or write through a symlinked .cache directory' do
    outside = @dir.join('outside').tap(&:mkpath)
    File.symlink(outside, output_dir.join('.cache'))

    memo = described_class.load(output_dir)
    memo.store('Post', 'abc', sample_unit)
    expect(memo.save).to be(false)
    expect(outside.join('model_unit_memo.json')).not_to exist
  end

  it 'skips caching a unit that contains an unserializable Ruby object' do
    memo = described_class.load(output_dir)
    unit = sample_unit
    unit.metadata[:regex] = /\Afoo\z/

    expect(memo.store('Post', 'abc', unit)).to be(false)
    expect(memo.save).to be(false)
  end

  it 'preserves envelope equality across JSON round-trip with non-string extraction_fingerprint values' do
    Woods.configuration.incremental_blast_radius_depth = :structural

    memo = described_class.load(output_dir)
    digest = described_class.digest_inputs(%w[Post v1])
    memo.store('Post', digest, sample_unit)
    expect(memo.save).to be(true)

    reloaded = described_class.load(output_dir)
    expect(reloaded.fetch('Post', digest, file_path: '/app/app/models/post.rb')).not_to be_nil
  end
end
