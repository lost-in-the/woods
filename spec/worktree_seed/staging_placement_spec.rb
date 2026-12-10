# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'tmpdir'
require 'woods/worktree_seed'

# The seed is staged inside the destination index directory, so moving the
# finished index into place is a rename on one filesystem even when the
# destination is a mount point. A rename that still crosses filesystems
# falls back to a full extraction, with a reason that names no host path.
RSpec.describe Woods::WorktreeSeed do
  let(:base) { File.realpath(Dir.mktmpdir('woods-seed-staging')) }
  let(:source) { File.join(base, 'seed') }
  let(:output) { File.join(base, 'worktree', 'tmp', 'woods') }
  let(:payload) { File.join(source, 'payloads', 'gen-1') }
  let(:extractions) { [] }
  let(:extractor) do
    seen = extractions
    Class.new do
      define_method(:initialize) { |output_dir:| @output_dir = output_dir.to_s }
      define_method(:extract_changed) { |_paths| seen << [:incremental, @output_dir] }
      define_method(:extract_all) { seen << [:full, @output_dir] }
      define_method(:raise_on_publication_failure!) { nil }
    end
  end
  let(:seed) do
    described_class.new(source_dir: source, output_dir: output, root: File.join(base, 'worktree'),
                        extractor: extractor)
  end

  before do
    FileUtils.mkdir_p(payload)
    File.write(File.join(payload, 'manifest.json'), JSON.generate('git_sha' => 'a' * 40))
    File.write(File.join(payload, 'source_inputs.json'), JSON.generate('root' => 'x'))
    File.write(File.join(source, Woods::SourceInputs::PrivateKey::FILE_NAME), 'k' * 32)
    allow(described_class::Verification).to receive(:refuse_unsafe_payload!).and_return(Pathname.new(payload))
    allow(described_class::Verification).to receive(:new)
      .and_return(instance_double(described_class::Verification, call: { 'git_sha' => 'a' * 40 }))
    allow(described_class::Changes).to receive(:new)
      .and_return(instance_double(described_class::Changes, since: []))
    allow(Woods::GitProvenance).to receive(:new)
      .and_return(instance_double(Woods::GitProvenance, to_h: { git_sha: 'b' * 40, git_branch: 'topic' }))
  end

  after { FileUtils.rm_rf(base) }

  def staging_entries
    Dir.glob(File.join(output, '.seed-*'), File::FNM_DOTMATCH) + Dir.glob("#{output}.seed-*")
  end

  it 'runs the incremental extraction in a staging directory inside the destination and leaves none behind' do
    result = seed.call
    expect(result.mode).to eq(:seeded), result.reason.to_s
    expect(extractions.map(&:first)).to eq([:incremental])
    expect(File.dirname(extractions.first.last)).to eq(output)
    expect(File.basename(extractions.first.last)).to start_with('.seed-')
    expect(Woods::Generation.new(output_dir: output).current.number).to eq(1)
    expect(staging_entries).to eq([])
  end

  it 'falls back to a full extraction naming a cross-device rename without any host path' do
    allow(File).to receive(:rename).and_wrap_original do |original, from, to|
      raise Errno::EXDEV, "@ rb_file_s_rename - (#{from}, #{to})" if File.dirname(to.to_s) == output

      original.call(from, to)
    end
    result = seed.call
    expect(result.mode).to eq(:full)
    expect(result.reason).to include('Errno::EXDEV')
    expect(result.reason).not_to include(base)
    expect(extractions.map(&:first)).to eq(%i[incremental full])
    expect(staging_entries).to eq([])
  end
end
