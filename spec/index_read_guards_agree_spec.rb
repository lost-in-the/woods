# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'pathname'
require 'tmpdir'
require 'woods'
require 'woods/dependency_graph'
require 'woods/flow_assembler'
require 'woods/index_file'
require 'woods/mcp/index_reader'
require 'woods/published_index'

# The rule "no symlink below the root, only regular files" lives in more
# than one implementation: Woods::IndexFile (which PublishedIndex's typed read
# is built on) and the unit reads of the Index Server reader and
# FlowAssembler, which keep their own descriptor checks. The same forms go
# through all of them here, the refusals named the same way, so they cannot
# drift apart.
RSpec.describe 'The index read guards agree' do
  let(:marker) { 'OUTSIDE-INDEX-MARKER' }

  around do |example|
    Dir.mktmpdir('woods-guards-agree') do |dir|
      @base = dir
      @index = File.join(dir, 'index')
      @payload = File.join(@index, 'payloads', 'real')
      @outside = File.join(dir, 'outside')
      FileUtils.mkdir_p([@outside, File.dirname(@payload)])
      FileUtils.cp_r(File.expand_path('fixtures/woods', __dir__), @payload)
      FileUtils.mkdir_p(File.join(@payload, 'flows'))
      File.write(File.join(@payload, 'flows', 'doc.json'), JSON.generate('entry_point' => 'A#b', 'steps' => []))
      # A contained payload link, as the layout allows.
      File.symlink(@payload, File.join(@index, 'payloads', 'current'))
      File.write(File.join(@index, 'generation.json'),
                 JSON.generate('number' => 1, 'token' => 't', 'payload' => 'payloads/current'))
      example.run
    end
  end

  unit_file = 'models/Post_a5554622.json'
  flow_unit = lambda do |index, _payload|
    payload = Woods::MCP::IndexReader.new(index).payload_dir
    graph = Woods::DependencyGraph.from_h(JSON.parse(File.read(File.join(payload, 'dependency_graph.json'))))
    Woods::FlowAssembler.new(graph: graph, extracted_dir: payload.to_s).send(:load_unit, 'Post')
  end
  # name => [file the guard reads, read given the index root and its payload root]
  guards = {
    'Woods::IndexFile' => ['flows/doc.json', ->(_index, payload) { Woods::IndexFile.read(payload, 'flows/doc.json') }],
    'IndexReader typed unit read' => [unit_file, lambda { |index, _payload|
      Woods::MCP::IndexReader.new(index).find_unit('Post', type: 'model')
    }],
    'IndexReader untyped unit read' => [unit_file, lambda { |index, _payload|
      Woods::MCP::IndexReader.new(index).find_unit('Post')
    }],
    # At this version PublishedIndex pins only payloads/gen-N, so it opens the payload as a flat index.
    'PublishedIndex typed unit read' => [unit_file, lambda { |_index, payload|
      Woods::PublishedIndex.open(payload) { |published| published.unit('Post', type: 'model') }
    }],
    'FlowAssembler unit read' => [unit_file, flow_unit]
  }.freeze

  # The refusal each form must give: [IndexFile reason, or nil for the reader's unit wording; message prefix].
  def expected(relative, form)
    unit = relative.start_with?('models/')
    directory = File.dirname(relative)
    case form
    when :file_link_outside, :file_link_inside
      unit ? [nil, "symlink unit file: #{directory}/"] : [:symlink, "symlink below the index root: #{relative}"]
    when :directory_link_outside, :directory_link_inside
      unit ? [nil, "symlink unit directory: #{directory}"] : [:symlink, "symlink below the index root: #{directory}"]
    else
      return [nil, "non-regular unit file: #{directory}/"] if unit

      [:non_regular, "not a regular file in the index: #{relative}"]
    end
  end

  def damage(form, relative)
    path = File.join(@payload, relative)
    case form
    when :file_link_outside
      File.write(File.join(@outside, File.basename(path)), File.read(path).sub('{', %({"note":"#{marker}",)))
      File.unlink(path)
      File.symlink(File.join(@outside, File.basename(path)), path)
    when :file_link_inside then move_and_link(path, File.join(@payload, "kept-#{File.basename(path)}"))
    when :directory_link_outside then move_and_link(File.dirname(path), File.join(@outside, 'dir'))
    # Named to sort after the link: FlowAssembler searches every directory in name order, so a real
    # directory met first would answer before the link is reached.
    when :directory_link_inside then move_and_link(File.dirname(path), File.join(@payload, 'zz-kept-dir'))
    when :directory_entry
      File.unlink(path)
      FileUtils.mkdir_p(path)
    when :fifo
      File.unlink(path)
      File.mkfifo(path)
    end
  end

  def move_and_link(path, target)
    FileUtils.mv(path, target)
    File.symlink(target, path)
  end

  def parsed(value)
    value.is_a?(String) ? JSON.parse(value) : value
  end

  def current
    File.join(@index, 'payloads', 'current')
  end

  guards.each do |name, (relative, read)|
    describe name do
      it 'reads through a contained payload link' do
        expect(parsed(read.call(@index, current))).to be_a(Hash)
      end

      it 'reads through an index root that is itself a link' do
        alias_root = File.join(@base, 'alias')
        File.symlink(@index, alias_root)
        expect(parsed(read.call(alias_root, File.join(alias_root, 'payloads', 'current')))).to be_a(Hash)
      end

      %i[file_link_outside file_link_inside directory_link_outside directory_link_inside
         directory_entry fifo].each do |form|
        it "refuses a #{form.to_s.tr('_', ' ')}, naming the relative path" do
          damage(form, relative)
          reason, message = expected(relative, form)
          expect { read.call(@index, current) }.to raise_error(IOError) { |error|
            expect(error.reason).to eq(reason) if reason
            expect(error.message).to start_with(message)
            expect(error.message).not_to include(@base)
            expect(error.message).not_to include(marker) if form == :file_link_outside
          }
        end
      end
    end
  end
end
