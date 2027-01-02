# frozen_string_literal: true

require 'pathname'
require 'woods/model_name_cache'

RSpec.shared_context 'extractor setup' do
  let(:tmp_dir) { Dir.mktmpdir }
  let(:rails_root) { Pathname.new(tmp_dir) }
  let(:logger) { double('Logger', error: nil, warn: nil, debug: nil, info: nil) }

  before do
    @_real_model_name_cache = Woods::ModelNameCache
    routes_double = double('Routes', named_routes: {})
    app_double = double('Application', routes: routes_double)
    stub_const('Rails', double('Rails', root: rails_root, logger: logger, application: app_double))
    cache_double = double('ModelNameCache', model_names: [], model_names_regex: /(?!)/, reset!: nil)
    stub_const('Woods::ModelNameCache', cache_double)
  end

  after do
    FileUtils.rm_rf(tmp_dir)
    @_real_model_name_cache.reset!
  end

  def create_file(relative_path, content)
    full_path = File.join(tmp_dir, relative_path)
    FileUtils.mkdir_p(File.dirname(full_path))
    File.write(full_path, content)
    full_path
  end
end
