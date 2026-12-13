# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'stringio'
require 'tmpdir'
require 'woods'
require 'woods/obsidian/vault_exporter'

# A Markdown or Obsidian vault below the index directory (its default place)
# is an index path: a linked vault root, or a linked directory inside it, is
# never written, read or swept through. A vault configured outside the index
# is used as given, through a link included.
RSpec.describe 'A vault below the index directory' do
  let(:stale_note) { "---\nwoods_managed: true\n---\nstale\n" }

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

  def export(vault, obsidian:)
    Woods::Obsidian::VaultExporter.new(index_dir: @index, vault_path: vault, obsidian: obsidian,
                                       output: StringIO.new).export_all
  end

  { false => 'markdown', true => 'obsidian_vault' }.each do |obsidian, default_dir|
    context "for the #{obsidian ? 'Obsidian' : 'plain Markdown'} flavor" do
      it 'writes nothing and deletes nothing through a linked vault root at its default place' do
        seed_owned_vault(@outside)
        File.symlink(@outside, File.join(@index, default_dir))
        before = outside_listing
        stats = export(File.join(@index, default_dir), obsidian: obsidian)
        expect(stats[:errors].join).to include("symlink below the index root: #{default_dir}")
        expect(stats[:errors].join).not_to include(@base)
        expect(outside_listing).to eq(before)
      end

      it 'exports a healthy default vault and sweeps its stale managed note' do
        vault = File.join(@index, default_dir)
        seed_owned_vault(vault)
        stats = export(vault, obsidian: obsidian)
        expect(stats[:errors]).to eq([])
        expect(stats[:exported]).to be_positive
        expect(stats[:swept]).to eq(1)
        expect(File.exist?(File.join(vault, 'archive/Stale.md'))).to be(false)
      end
    end
  end

  it 'deletes no managed note through a linked directory inside a vault below the index' do
    vault = File.join(@index, 'markdown')
    FileUtils.mkdir_p(File.join(@index, 'kept-archive'))
    File.write(File.join(@index, 'kept-archive', 'Stale.md'), stale_note)
    seed_owned_vault(vault, note: 'notes/Placeholder.md')
    File.delete(File.join(vault, 'notes/Placeholder.md'))
    File.symlink(File.join(@index, 'kept-archive'), File.join(vault, 'archive'))
    stats = export(vault, obsidian: false)
    expect(stats[:errors]).to eq([])
    expect(File.read(File.join(@index, 'kept-archive', 'Stale.md'))).to eq(stale_note)
  end

  it 'exports to, and sweeps, a vault outside the index reached through a link' do
    seed_owned_vault(@outside)
    link = File.join(@base, 'vault-link')
    File.symlink(@outside, link)
    stats = export(link, obsidian: false)
    expect(stats[:errors]).to eq([])
    expect(stats[:exported]).to be_positive
    expect(File.exist?(File.join(@outside, 'archive/Stale.md'))).to be(false)
  end
end
