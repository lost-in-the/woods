# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'fileutils'
require 'woods'
require 'woods/payload_store'

RSpec.describe Woods::PayloadStore do
  subject(:store) { described_class.new(tmpdir) }

  let(:tmpdir) { Dir.mktmpdir }

  after { FileUtils.rm_rf(tmpdir) }

  describe '#root' do
    it 'returns a Pathname named payloads under the output directory' do
      expect(store.root).to eq(Pathname.new(tmpdir).join('payloads'))
    end
  end

  describe '.name_for' do
    it 'is relative to the output directory, which is the pointer contract' do
      expect(described_class.name_for(42)).to eq('payloads/gen-42')
    end
  end

  describe '#create' do
    it 'creates the directory for a generation number' do
      dir = store.create(7)

      expect(dir).to eq(Pathname.new(tmpdir).join('payloads/gen-7'))
      expect(dir).to be_directory
    end

    # A run that raised after building its payload but before bumping leaves a
    # directory nothing points at. Re-using it would publish that run's
    # half-written files alongside this one's.
    it 'empties an orphaned directory left by a failed run' do
      dir = store.create(7)
      File.write(dir.join('stale.json'), '{}')

      reused = store.create(7)

      expect(reused.children).to be_empty
    end
  end

  # Private stages (#1004): a writer's own directory, never a generation.
  describe 'private writer stages' do
    it 'names a stage by generation and owner, outside the gen-<n> pattern' do
      expect(store.stage_path_for(5, 'abc123').basename.to_s).to eq('.stage-5-abc123')
    end

    it 'refuses an owner that could escape the payload root' do
      ['../x', 'a/b', '', 'a b'].each do |owner|
        expect { store.stage_path_for(5, owner) }.to raise_error(ArgumentError)
      end
    end

    it "never empties another writer's stage for the same generation" do
      theirs = store.create_stage(5, 'writer-b')
      File.write(theirs.join('unit.json'), 'b')

      mine = store.create_stage(5, 'writer-a')

      expect(mine).not_to eq(theirs)
      expect(File.read(theirs.join('unit.json'))).to eq('b')
    end

    it 'empties a stage the same owner left earlier' do
      first = store.create_stage(5, 'writer-a')
      File.write(first.join('leftover.json'), 'x')

      expect(store.create_stage(5, 'writer-a').children).to be_empty
    end

    it 'promotes a stage to gen-<n> and leaves no stage behind' do
      stage = store.create_stage(5, 'writer-a')
      File.write(stage.join('manifest.json'), '{}')

      promoted = store.promote(stage, 5)

      expect(promoted).to eq(store.path_for(5))
      expect(File.read(promoted.join('manifest.json'))).to eq('{}')
      expect(stage).not_to exist
    end

    # A durable marker must never name a generation whose directory entry a
    # crash could still lose: the rename itself is flushed.
    it 'fsyncs the payload root after the rename' do
      stage = store.create_stage(5, 'writer-a')
      synced = []
      allow(Woods::AtomicFile).to receive(:fsync_directory).and_wrap_original do |original, dir|
        synced << [dir.to_s, store.path_for(5).directory?]
        original.call(dir)
      end

      store.promote(stage, 5)

      expect(synced).to eq([[store.root.to_s, true]])
    end

    it 'is not a generation to retention' do
      stage = store.create_stage(9, 'writer-a')
      FileUtils.mkdir_p(store.path_for(1))

      expect(store.prune(keep: 1, protect: 1)).to eq([])
      expect(stage).to be_directory
    end

    describe '#discard_stage' do
      it 'removes a stage' do
        stage = store.create_stage(5, 'writer-a')

        store.discard_stage(stage)

        expect(stage).not_to exist
      end

      it 'never removes a generation, even when handed its path' do
        FileUtils.mkdir_p(store.path_for(5))

        store.discard_stage(store.path_for(5))

        expect(store.path_for(5)).to be_directory
      end

      it 'never removes a stage-named directory outside the payload root' do
        outside = Pathname.new(tmpdir).join('.stage-5-writer-a')
        FileUtils.mkdir_p(outside)

        store.discard_stage(outside)

        expect(outside).to be_directory
      end
    end

    # Age is the only evidence a stage is abandoned: a takeover never deletes
    # a stage another writer may still be writing.
    describe '#sweep_abandoned_stages' do
      let(:day) { described_class::ABANDONED_STAGE_AGE }

      def age(path, seconds)
        old = Time.now - seconds
        File.utime(old, old, path.to_s)
      end

      it "removes another writer's stage untouched for longer than a day" do
        stage = store.create_stage(5, 'crashed')
        age(stage, day + 60)

        expect(store.sweep_abandoned_stages).to eq(['.stage-5-crashed'])
        expect(stage).not_to exist
      end

      it "keeps another writer's stage younger than a day" do
        stage = store.create_stage(5, 'paused')
        age(stage, day - 60)

        expect(store.sweep_abandoned_stages).to eq([])
        expect(stage).to be_directory
      end

      it "keeps the caller's own stage whatever its age" do
        stage = store.create_stage(5, 'mine')
        age(stage, day + 60)

        expect(store.sweep_abandoned_stages(except: stage)).to eq([])
        expect(stage).to be_directory
      end

      it 'never removes a generation' do
        FileUtils.mkdir_p(store.path_for(1))
        age(store.path_for(1), day + 60)

        store.sweep_abandoned_stages

        expect(store.path_for(1)).to be_directory
      end
    end
  end

  describe '#clone' do
    it 'reproduces the source tree' do
      source = store.create(1)
      FileUtils.mkdir_p(source.join('models'))
      File.write(source.join('manifest.json'), '{"total_units":1}')
      File.write(source.join('models/Post.json'), '{"identifier":"Post"}')

      target = store.create(2)
      store.clone(source, target)

      expect(target.join('manifest.json').read).to eq('{"total_units":1}')
      expect(target.join('models/Post.json').read).to eq('{"identifier":"Post"}')
    end

    it 'leaves out the *.json files of directories a caller will rewrite, and nothing else' do
      source = store.create(1)
      FileUtils.mkdir_p(source.join('models/notes'))
      FileUtils.mkdir_p(source.join('flows/models'))
      File.write(source.join('manifest.json'), '{}')
      File.write(source.join('models/Post.json'), '{"identifier":"Post"}')
      File.write(source.join('models/_index.json'), '[]')
      File.write(source.join('models/README.txt'), 'kept')
      File.write(source.join('models/notes/Post.json'), '{}')
      File.write(source.join('flows/models/Post.json'), '{}')

      target = store.create(2)
      store.clone(source, target, without_json: %w[models])

      expect(target.join('models/Post.json')).not_to exist
      expect(target.join('models/_index.json')).not_to exist
      expect(target.join('models/README.txt')).to exist
      expect(target.join('models/notes/Post.json')).to exist
      expect(target.join('manifest.json')).to exist
      expect(target.join('flows/models/Post.json')).to exist
    end

    it 'keeps a directory whose name ends in .json when leaving out a family\'s JSON files' do
      source = store.create(1)
      FileUtils.mkdir_p(source.join('models/archive.json'))
      File.write(source.join('models/Post.json'), '{}')
      File.write(source.join('models/archive.json/notes.txt'), 'kept')
      File.write(source.join('models/archive.json/Old.json'), '{}')

      target = store.create(2)
      store.clone(source, target, without_json: %w[models])

      expect(target.join('models/Post.json')).not_to exist
      expect(target.join('models/archive.json/notes.txt').read).to eq('kept')
      expect(target.join('models/archive.json/Old.json')).to exist
    end

    it 'clones nested Unicode paths with a trailing source separator and preserves old bytes' do
      source = store.create(1)
      relative = 'models/nested space/élève.json'
      FileUtils.mkdir_p(source.join(File.dirname(relative)))
      File.binwrite(source.join(relative), 'original')
      target = store.create(2)

      store.clone("#{source}/", target)

      expect(target.join(relative).binread).to eq('original')
      expect(target.join(relative).stat.ino).to eq(source.join(relative).stat.ino)
      Woods::AtomicFile.write(target.join(relative), 'changed')
      expect(source.join(relative).binread).to eq('original')
      expect(target.join(relative).binread).to eq('changed')
    end

    it 'hardlinks rather than copying, so cloning costs no data' do
      source = store.create(1)
      File.write(source.join('manifest.json'), '{}')
      target = store.create(2)

      store.clone(source, target)

      expect(target.join('manifest.json').stat.ino).to eq(source.join('manifest.json').stat.ino)
    end

    # The whole reason hardlinking is safe: every writer against a payload goes
    # through AtomicFile, which renames a fresh tempfile over the path. A
    # rename replaces the directory entry and leaves the old inode alone, so
    # the previous generation keeps its bytes. A bare File.write would edit the
    # inode both generations share and corrupt the one a reader is pinned to.
    it 'leaves the source untouched when an AtomicFile write replaces a clone' do
      source = store.create(1)
      File.write(source.join('manifest.json'), 'v1')
      target = store.create(2)
      store.clone(source, target)

      Woods::AtomicFile.write(target.join('manifest.json'), 'v2')

      expect(source.join('manifest.json').read).to eq('v1')
      expect(target.join('manifest.json').read).to eq('v2')
    end

    it 'reproduces a deeply nested tree, every file and every directory' do
      source = store.create(1)
      FileUtils.mkdir_p(source.join('flows/nested/deeper'))
      FileUtils.mkdir_p(source.join('models'))
      File.write(source.join('manifest.json'), '{}')
      File.write(source.join('models/Post.json'), '{"identifier":"Post"}')
      File.write(source.join('flows/flow_index.json'), '{}')
      File.write(source.join('flows/nested/deeper/OrdersController_show.json'), '{"entry_point":"x"}')

      target = store.create(2)
      store.clone(source, target)

      relative = lambda do |root|
        Dir.glob(File.join(root.to_s, '**', '*'), File::FNM_DOTMATCH)
           .reject { |path| %w[. ..].include?(File.basename(path)) }
           .map { |path| Pathname.new(path).relative_path_from(root).to_s }.sort
      end
      expect(relative.call(target)).to eq(relative.call(source))
      expect(target.join('flows/nested/deeper/OrdersController_show.json').read).to eq('{"entry_point":"x"}')
    end

    # `Pathname#find` visits a directory before its children, so by the time a
    # file is replicated its directory has already been created. `mkdir_p` per
    # file was one stat-heavy syscall chain per unit on a payload of 8000+, all
    # of it re-proving what the previous entry established.
    it 'creates each directory once rather than once per file' do
      source = store.create(1)
      FileUtils.mkdir_p(source.join('models'))
      5.times { |i| File.write(source.join("models/Unit#{i}.json"), '{}') }
      File.write(source.join('manifest.json'), '{}')
      target = store.create(2)

      created = []
      allow(FileUtils).to receive(:mkdir_p).and_wrap_original do |original, path, **options|
        created << path.to_s
        original.call(path, **options)
      end

      store.clone(source, target)

      expect(created.sort).to eq([target.to_s, target.join('models').to_s].sort)
    end

    it 'classifies each ordinary entry once while seeding the payload' do
      source = store.create(1)
      FileUtils.mkdir_p(source.join('models'))
      file = source.join('models/Post.json').to_s
      File.write(file, '{}')
      target = store.create(2)
      allow(File).to receive(:lstat).and_call_original
      allow(File).to receive(:directory?).and_call_original

      store.clone(source, target)

      expect(File).to have_received(:lstat).with(file).once
      expect(File).not_to have_received(:directory?).with(file)
      expect(target.join('models/Post.json').read).to eq('{}')
    end

    it 'retains independent directories and unchanged files after pruning their source generation' do
      source = store.create(1)
      FileUtils.mkdir_p(source.join('models/empty'))
      File.write(source.join('models/Post.json'), 'original')
      target = store.create(2)
      store.clone(source, target)

      store.prune(keep: 1, protect: 2)

      expect(source).not_to exist
      expect(target.join('models/empty')).to be_directory
      expect(target.join('models/Post.json').read).to eq('original')
    end

    it 'does not omit hidden entries' do
      source = store.create(1)
      FileUtils.mkdir_p(source.join('models'))
      File.write(source.join('models/.hidden.json'), '{}')
      target = store.create(2)

      store.clone(source, target)

      expect(target.join('models/.hidden.json').read).to eq('{}')
    end

    # Seeding never copies or links through a symbolic link or a special
    # file: a copy fallback (or a link(2) that follows links) would turn it
    # into a regular file holding what it points at.
    [false, true].each do |cross_device|
      context(cross_device ? 'when hard links fall back to copies' : 'with hard links') do
        before { allow(File).to receive(:link).and_raise(Errno::EXDEV) if cross_device }

        let(:outside) { Pathname.new(tmpdir).join('outside.json').tap { |path| path.write('OUTSIDE') } }
        let(:source) { store.create(1).tap { |dir| FileUtils.mkdir_p(dir.join('models')) } }
        let(:target) { store.create(2) }

        def expect_seed_refused(message)
          expect { store.clone(source, target) }.to raise_error(Woods::IndexFile::Refused, message) { |error|
            expect(error.message).not_to include(tmpdir)
          }
          expect(Dir.glob(target.join('**/*').to_s).map { |path| File.read(path) if File.file?(path) })
            .not_to include('OUTSIDE')
        end

        it 'refuses a file symlink' do
          File.symlink(outside, source.join('models/Post.json'))
          expect_seed_refused('symlink below the index root: payloads/gen-1/models/Post.json')
        end

        it 'refuses a directory symlink instead of descending or skipping it' do
          FileUtils.mkdir_p(Pathname.new(tmpdir).join('elsewhere'))
          File.symlink(Pathname.new(tmpdir).join('elsewhere'), source.join('models/linked'))
          expect_seed_refused('symlink below the index root: payloads/gen-1/models/linked')
        end

        it 'refuses a FIFO' do
          File.mkfifo(source.join('models/Post.json'))
          expect_seed_refused('not a regular file in the index: payloads/gen-1/models/Post.json')
        end

        it 'still seeds regular files' do
          File.write(source.join('models/Post.json'), '{}')
          store.clone(source, target)
          expect(target.join('models/Post.json').read).to eq('{}')
        end
      end
    end

    describe 'its own root' do
      let(:outside) { Dir.mktmpdir('woods-clone-outside').tap { |dir| File.write(File.join(dir, 'x.json'), 'OUT') } }

      after { FileUtils.rm_rf(outside) }

      it 'refuses a source link that resolves outside the output directory, and a source outside it' do
        File.symlink(outside, store.root.tap(&:mkpath).join('gen-9'))
        expect { store.clone(store.root.join('gen-9'), store.create(2)) }
          .to raise_error(Woods::IndexFile::Refused, 'index path leaves the index root: payloads/gen-9')
        expect { store.clone(outside, store.create(3)) }
          .to raise_error(Woods::IndexFile::Refused, 'index path leaves the index root')
        expect(Dir.children(store.create(4))).to eq([])
      end

      it 'clones through a source link that resolves inside the output directory' do
        real = store.create(1)
        File.write(real.join('x.json'), 'IN')
        File.symlink(real, store.root.join('current'))
        target = store.create(2)
        store.clone(store.root.join('current'), target)
        expect(target.join('x.json').read).to eq('IN')
      end
    end

    it 'is a no-op when the source does not exist' do
      target = store.create(2)

      expect { store.clone(Pathname.new(tmpdir).join('nope'), target) }.not_to raise_error
      expect(target.children).to be_empty
    end
  end

  describe '#prune' do
    it 'keeps the newest generations and removes the rest' do
      (1..5).each { |n| store.create(n) }

      store.prune(keep: 2, protect: 5)

      expect(store.root.children.map { |c| c.basename.to_s }.sort).to eq(%w[gen-4 gen-5])
    end

    # Retention must never take the directory generation.json names, however
    # the counting works out — that is the live index.
    it 'never removes the protected generation' do
      (1..3).each { |n| store.create(n) }

      store.prune(keep: 1, protect: 1)

      expect(store.root.children.map { |c| c.basename.to_s }).to include('gen-1')
    end

    it 'reports which generations it removed' do
      (1..4).each { |n| store.create(n) }

      expect(store.prune(keep: 2, protect: 4)).to contain_exactly(1, 2)
    end

    it 'ignores directories that are not generation payloads' do
      store.create(1)
      FileUtils.mkdir_p(store.root.join('scratch'))

      store.prune(keep: 1, protect: 1)

      expect(store.root.join('scratch')).to be_directory
    end

    it 'is a no-op when no payloads have been published' do
      expect { store.prune(keep: 2, protect: 1) }.not_to raise_error
    end

    # If generation.json is ever lost and the counter restarts lower, stale
    # high-numbered directories from before the reset must not be mistaken
    # for the newest generations — `sort.last(keep)` alone would retain them
    # forever while pruning the genuinely-previous one.
    it 'removes directories numbered above the protected generation as superseded leftovers' do
      [1, 2, 5, 6].each { |n| store.create(n) }

      removed = store.prune(keep: 2, protect: 2)

      expect(removed).to contain_exactly(5, 6)
      expect(store.root.children.map { |c| c.basename.to_s }.sort).to eq(%w[gen-1 gen-2])
    end
  end

  describe '#link_or_copy' do
    it 'hardlinks by default' do
      source = Pathname.new(tmpdir).join('source.json')
      File.write(source, '{}')
      destination = Pathname.new(tmpdir).join('destination.json')

      store.link_or_copy(source, destination)

      expect(destination.stat.ino).to eq(source.stat.ino)
    end

    # The same fallback #clone relies on for a payload spanning a device
    # boundary. Extractor#seed_payload_from_flat_root routes its file-level
    # linking through this method rather than a bare FileUtils.ln so it gets
    # the fallback too.
    it 'copies instead of raising when the filesystem refuses a hardlink' do
      source = Pathname.new(tmpdir).join('source.json')
      File.write(source, '{"a":1}')
      destination = Pathname.new(tmpdir).join('destination.json')
      allow(File).to receive(:link).and_raise(Errno::EXDEV, 'cross-device link')

      expect { store.link_or_copy(source, destination) }.not_to raise_error
      expect(destination.read).to eq('{"a":1}')
    end
  end
end
