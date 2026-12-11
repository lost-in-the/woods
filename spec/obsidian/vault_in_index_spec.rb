# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'stringio'
require 'timeout'
require 'tmpdir'
require 'woods'
require 'woods/obsidian/vault_exporter'

# An Obsidian vault below the index directory (its default place) is an index
# path: a linked vault root, or a linked directory inside it, is never
# written, read or swept through. A vault configured outside the index is
# used as given, through a link included.
RSpec.describe 'A vault below the index directory' do
  let(:stale_note) { "---\nwoods_managed: true\n---\nstale\n" }
  let(:default_dir) { 'obsidian_vault' }

  around do |example|
    Dir.mktmpdir('woods-vault') do |dir|
      @base = dir
      @index = File.join(dir, 'index')
      @outside = File.join(dir, 'outside')
      FileUtils.mkdir_p([@index, @outside])
      FileUtils.cp_r(Dir.glob(File.expand_path('../fixtures/woods/*', __dir__)), @index)
      example.run
    end
  end

  def outside_listing
    Dir.glob(File.join(@outside, '**', '*'), File::FNM_DOTMATCH).sort.map do |path|
      [path, File.file?(path) ? File.binread(path) : :dir]
    end
  end

  # An owned vault holding one managed note no export writes, which the sweep removes.
  def seed_owned_vault(dir, note: 'archive/Stale.md')
    FileUtils.mkdir_p(File.dirname(File.join(dir, note)))
    File.write(File.join(dir, note), stale_note)
    File.write(File.join(dir, Woods::Obsidian::VaultExporter::SENTINEL), '')
  end

  def export(vault)
    Woods::Obsidian::VaultExporter.new(index_dir: @index, vault_path: vault, output: StringIO.new).export_all
  end

  it 'writes nothing and deletes nothing through a linked vault root at its default place' do
    seed_owned_vault(@outside)
    File.symlink(@outside, File.join(@index, default_dir))
    before = outside_listing
    stats = export(File.join(@index, default_dir))
    expect(stats[:errors].join).to include("symlink below the index root: #{default_dir}")
    expect(stats[:errors].join).not_to include(@base)
    expect(outside_listing).to eq(before)
  end

  it 'writes nothing through a linked directory on the way from the index to the vault' do
    seed_owned_vault(File.join(@outside, 'vault'))
    File.symlink(@outside, File.join(@index, 'exports'))
    before = outside_listing
    stats = export(File.join(@index, 'exports', 'vault'))
    expect(stats[:errors].join).to include('symlink below the index root: exports')
    expect(outside_listing).to eq(before)
  end

  it 'writes nothing through a linked note directory inside a vault below the index' do
    vault = File.join(@index, default_dir)
    seed_owned_vault(vault)
    FileUtils.mkdir_p(File.join(@outside, 'models'))
    File.symlink(File.join(@outside, 'models'), File.join(vault, 'models'))
    before = outside_listing
    expect(export(vault)[:errors]).not_to be_empty
    expect(outside_listing).to eq(before)
    expect(File.read(File.join(vault, 'archive/Stale.md'))).to eq(stale_note)
  end

  it 'deletes no managed note through a linked directory inside a vault below the index' do
    vault = File.join(@index, default_dir)
    FileUtils.mkdir_p(File.join(@index, 'kept-archive'))
    File.write(File.join(@index, 'kept-archive', 'Stale.md'), stale_note)
    seed_owned_vault(vault, note: 'notes/Placeholder.md')
    File.delete(File.join(vault, 'notes/Placeholder.md'))
    File.symlink(File.join(@index, 'kept-archive'), File.join(vault, 'archive'))
    stats = export(vault)
    expect(stats[:errors]).to eq([])
    expect(File.read(File.join(@index, 'kept-archive', 'Stale.md'))).to eq(stale_note)
  end

  it 'neither reads through nor deletes a linked note or a FIFO note in a vault below the index' do
    vault = File.join(@index, default_dir)
    seed_owned_vault(vault, note: 'notes/Placeholder.md')
    File.delete(File.join(vault, 'notes/Placeholder.md'))
    File.write(File.join(@outside, 'Stale.md'), stale_note)
    File.symlink(File.join(@outside, 'Stale.md'), File.join(vault, 'notes/Stale.md'))
    File.mkfifo(File.join(vault, 'notes/Pipe.md'))
    stats = Timeout.timeout(10) { export(vault) }
    expect(stats[:errors]).to eq([])
    expect(File.symlink?(File.join(vault, 'notes/Stale.md'))).to be(true)
    expect(File.ftype(File.join(vault, 'notes/Pipe.md'))).to eq('fifo')
  end

  it 'exports a healthy default vault and sweeps its stale managed note' do
    vault = File.join(@index, default_dir)
    seed_owned_vault(vault)
    stats = export(vault)
    expect(stats[:errors]).to eq([])
    expect(stats[:exported]).to be_positive
    expect(stats[:swept]).to eq(1)
    expect(File.exist?(File.join(vault, 'archive/Stale.md'))).to be(false)
  end

  it 'exports to, and sweeps, a vault outside the index reached through a link' do
    seed_owned_vault(@outside)
    link = File.join(@base, 'vault-link')
    File.symlink(@outside, link)
    stats = export(link)
    expect(stats[:errors]).to eq([])
    expect(stats[:exported]).to be_positive
    expect(File.exist?(File.join(@outside, 'archive/Stale.md'))).to be(false)
  end
end
