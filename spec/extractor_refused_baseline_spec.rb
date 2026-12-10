# frozen_string_literal: true

require 'spec_helper'
require 'woods/extractor'

# An incremental run reads the published generation's graph back as its
# baseline, and a published run's snapshot reads the payload manifest.
# Both go through Woods::IndexFile: a symlinked graph stops the run before
# it publishes, and a symlinked manifest captures no snapshot.
RSpec.describe 'Extractor reads of a damaged baseline' do
  include_context 'isolated Woods runtime'

  let(:marker) { 'OUTSIDE-INDEX-MARKER' }
  let(:output) { @root.join('index') }
  let(:extractor) { Woods::Extractor.new(output_dir: output) }
  let(:logger) { double('Logger').as_null_object }

  around do |example|
    Dir.mktmpdir('woods-refused-baseline') do |root|
      @root = Pathname.new(root)
      @outside = @root.join('outside').tap(&:mkpath)
      example.run
    end
  end

  before do
    require 'woods'
    stub_const('Rails', double('Rails', root: @root, logger: logger))
    @original_config = Woods.configuration
    Woods.configuration = Woods::Configuration.new
    allow(extractor).to receive(:safe_eager_load!)
    allow(extractor).to receive(:prepare_source_reference_baseline)
  end

  after { Woods.configuration = @original_config }

  def publish_generation
    directory = Woods::PayloadStore.new(output).create(1)
    directory.join('manifest.json').write(JSON.generate(woods_version: '2.0.0', total_units: 0, counts: {}))
    directory.join('dependency_graph.json').write(JSON.generate(nodes: {}, edges: {}, reverse: {}, file_map: {}))
    Woods::Generation.new(output_dir: output).bump!(reason: 'full', payload: Woods::PayloadStore.name_for(1))
    directory
  end

  def link_outside(path, content)
    @outside.join(path.basename).write(content)
    path.delete
    File.symlink(@outside.join(path.basename), path)
  end

  def changed_rake_file
    path = @root.join('lib/tasks/lantern.rake')
    path.dirname.mkpath
    path.write('task :light')
    [path.to_s]
  end

  it 'refuses an incremental run over a symlinked graph and keeps the published generation' do
    payload = publish_generation
    link_outside(payload.join('dependency_graph.json'),
                 JSON.generate(nodes: { marker => { type: 'model' } }, edges: {}, reverse: {}, file_map: {}))
    before = Woods::Generation.new(output_dir: output).current

    expect { extractor.extract_changed(changed_rake_file) }.to raise_error(Woods::ExtractionError) { |error|
      expect(error.message).to include('symlink below the index root: payloads/gen-1/dependency_graph.json')
      expect(error.message).not_to include(marker, @outside.to_s)
    }
    after = Woods::Generation.new(output_dir: output).current
    expect([after.number, after.token, after.payload]).to eq([before.number, before.token, before.payload])
    expect(extractor.dependency_graph.node_exists?(marker)).to be(false)
  end

  describe 'seeding the payload' do
    [false, true].each do |cross_device|
      context(cross_device ? 'when hard links fall back to copies' : 'with hard links') do
        before { allow(File).to receive(:link).and_raise(Errno::EXDEV) if cross_device }

        def expect_seed_refused(relative, &run)
          expect(&run).to raise_error(Woods::ExtractionError) { |error|
            expect(error.message).to include("symlink below the index root: #{relative}")
            expect(error.message).not_to include(@outside.to_s)
          }
          expect(staged_text).not_to include(marker)
        end

        # Everything the refused seed left as regular files in a payload.
        def staged_text
          Dir.glob(output.join('payloads/**/*').to_s).select { |path| File.file?(path) && !File.symlink?(path) }
             .map { |path| File.read(path) }.join
        end

        it 'refuses a flat-root file that is a symlink' do
          output.mkpath
          link_outside(output.join('SUMMARY.md').tap { |path| path.write('x') }, marker)
          expect_seed_refused('SUMMARY.md') { extractor.send(:begin_payload!) }
          expect(Woods::Generation.new(output_dir: output).current.number).to eq(0)
        end

        it 'refuses a flat-root type directory that is a symlink' do
          output.mkpath
          @outside.join('models').mkpath
          @outside.join('models', 'Post.json').write(marker)
          File.symlink(@outside.join('models'), output.join('models'))
          expect_seed_refused('models') { extractor.send(:begin_payload!) }
        end

        it 'refuses a file symlink in the published payload, and keeps the generation' do
          payload = publish_generation
          link_outside(payload.join('SUMMARY.md').tap { |path| path.write('x') }, marker)
          before = Woods::Generation.new(output_dir: output).current
          expect_seed_refused('payloads/gen-1/SUMMARY.md') { extractor.send(:begin_payload!, strict: true) }
          expect(Woods::Generation.new(output_dir: output).current.token).to eq(before.token)
        end

        # The generation.json payload pointer names the seed source; it is
        # resolved inside the index root, never followed out of it.
        def point_generation_at(payload)
          output.mkpath
          output.join('generation.json').write(JSON.generate('number' => 1, 'token' => 'pointer', 'payload' => payload))
        end

        def outside_payload
          @outside.join('payload').tap do |dir|
            dir.join('models').mkpath
            dir.join('models', 'Post.json').write(marker)
            dir.join('manifest.json').write(JSON.generate('woods_version' => '2.0.0', 'note' => marker))
          end
        end

        def expect_pointer_refused(message)
          expect { extractor.send(:begin_payload!, strict: true) }.to raise_error(Woods::ExtractionError) { |error|
            expect(error.message).to include(message)
            expect(error.message).not_to include(@outside.to_s, @root.to_s)
            expect(error.cause).to be_nil
          }
          expect(staged_text).not_to include(marker)
        end

        it 'refuses a payload pointer whose directory is a link resolving outside the index' do
          output.join('payloads').mkpath
          File.symlink(outside_payload, output.join('payloads', 'gen-1'))
          point_generation_at('payloads/gen-1')
          expect_pointer_refused('index path leaves the index root: payloads/gen-1')
        end

        it 'refuses a payload pointer that leaves the index' do
          outside_payload
          point_generation_at('../outside/payload')
          expect_pointer_refused('index path leaves the index root')
        end

        it 'refuses an absolute payload pointer' do
          point_generation_at(outside_payload.to_s)
          expect_pointer_refused('index path is absolute')
        end

        it 'still seeds a flat index from the root when the payload pointer is empty' do
          output.mkpath
          output.join('SUMMARY.md').write('flat')
          point_generation_at('')
          extractor.send(:begin_payload!, strict: true)
          expect(extractor.payload_dir.join('SUMMARY.md').read).to eq('flat')
        end

        it 'still seeds from a payload pointer naming a link that resolves inside the index' do
          payload = publish_generation
          payload.join('SUMMARY.md').write('seeded')
          File.symlink(payload, output.join('payloads', 'current'))
          point_generation_at('payloads/current')
          extractor.send(:begin_payload!, strict: true)
          expect(extractor.payload_dir.join('SUMMARY.md').read).to eq('seeded')
        end
      end
    end
  end

  it 'captures no snapshot from a symlinked manifest, and logs the refusal' do
    Woods.configuration.enable_snapshots = true
    payload = publish_generation
    link_outside(payload.join('manifest.json'), JSON.generate(git_sha: 'abc123', note: marker))
    extractor.instance_variable_set(:@payload_dir, payload)
    allow(extractor).to receive(:build_snapshot_store)

    extractor.send(:capture_snapshot)

    expect(extractor).not_to have_received(:build_snapshot_store)
    expect(logger).to have_received(:error)
      .with('[Woods] Snapshot capture failed (Woods::IndexFile::Refused): symlink below the index root: manifest.json')
  end
end
