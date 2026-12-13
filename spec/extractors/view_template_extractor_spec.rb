# frozen_string_literal: true

require 'spec_helper'
require 'set'
require 'tmpdir'
require 'fileutils'
require 'woods'
require 'woods/model_name_cache'
require 'woods/extractors/view_template_extractor'

RSpec.describe Woods::Extractors::ViewTemplateExtractor do
  include_context 'extractor setup'

  it_behaves_like 'extracts multibyte source under a POSIX locale',
                  path: 'app/views/widgets/index.html.erb',
                  source: <<~SOURCE,
                    <h1>Widgets — all</h1>
                    <%= render 'list' %>
                  SOURCE
                  identifier: 'widgets/index.html.erb'

  # Stub engine implementing the ViewEngines::Base contract. Reused by
  # the supported_template_engines aggregation tests and the engine
  # dispatch tests below.
  let(:fake_engine_class) do
    Class.new(Woods::Extractors::ViewEngines::Base) do
      def name
        :fake
      end

      def extensions
        ['.fake']
      end

      def scan_partials(_source)
        []
      end

      def scan_instance_variables(_source)
        []
      end

      def scan_helpers(_source)
        ['fake_helper']
      end

      def resolve_partial_identifier(partial_name, _current_identifier)
        "_#{partial_name}.fake"
      end

      def scan_navigation_candidates(_source)
        []
      end
    end
  end

  describe '.supported_template_engines' do
    it 'returns the engine names currently wired into the orchestrator' do
      expect(described_class.supported_template_engines).to eq(%i[erb haml jbuilder])
    end

    it 'is aggregated from ENGINES — adding an engine extends the list' do
      stub_const(
        "#{described_class}::ENGINES",
        [Woods::Extractors::ViewEngines::Erb, fake_engine_class].freeze
      )
      expect(described_class.supported_template_engines).to eq(%i[erb fake])
    end

    it 'returns a frozen array' do
      expect(described_class.supported_template_engines).to be_frozen
    end
  end

  describe 'engine dispatch' do
    before do
      stub_const(
        "#{described_class}::ENGINES",
        [Woods::Extractors::ViewEngines::Erb, fake_engine_class].freeze
      )
    end

    it 'globs files for every registered engine' do
      create_file('app/views/home/index.html.erb', '<h1>Home</h1>')
      create_file('app/views/home/widget.fake', 'fake source')
      identifiers = described_class.new.extract_all.map(&:identifier)
      expect(identifiers).to contain_exactly('home/index.html.erb', 'home/widget.fake')
    end

    it 'routes each file to the matching engine based on extension' do
      create_file('app/views/home/widget.fake', 'fake source')
      units = described_class.new.extract_all
      expect(units.first.metadata[:template_engine]).to eq('fake')
    end

    it 'delegates scanning to the matched engine' do
      create_file('app/views/home/widget.fake', 'fake source')
      units = described_class.new.extract_all
      expect(units.first.metadata[:helpers_called]).to eq(['fake_helper'])
    end

    it 'returns nil from #extract_view_template_file for unregistered extensions' do
      unit = described_class.new.extract_view_template_file('/path/to/thing.unknown')
      expect(unit).to be_nil
    end
  end

  describe 'partial resolution across engines' do
    before do
      stub_const(
        "#{described_class}::ENGINES",
        [Woods::Extractors::ViewEngines::Erb, fake_engine_class].freeze
      )
    end

    def render_targets(identifier)
      unit = described_class.new.extract_all.find { |u| u.identifier == identifier }
      unit.dependencies.select { |d| d[:via] == :render }.map { |d| d[:target] }
    end

    it 'resolves to the partial file that exists under another engine' do
      create_file('app/views/widgets/show.html.erb', "<%= render 'ledgers/summary' %>")
      create_file('app/views/ledgers/_summary.fake', 'fake source')
      expect(render_targets('widgets/show.html.erb')).to eq(['ledgers/_summary.fake'])
    end

    it "prefers the renderer's own format when partials exist under several engines" do
      create_file('app/views/widgets/show.html.erb', "<%= render 'summary' %>")
      create_file('app/views/widgets/_summary.fake', 'fake source')
      create_file('app/views/widgets/_summary.html.erb', '<p>summary</p>')
      expect(render_targets('widgets/show.html.erb')).to eq(['widgets/_summary.html.erb'])
    end

    it "falls back to the engine's own identifier when no partial file exists" do
      create_file('app/views/widgets/show.html.erb', "<%= render 'shipments/missing' %>")
      expect(render_targets('widgets/show.html.erb')).to eq(['shipments/_missing.html.erb'])
    end
  end

  describe '#extract_all' do
    context 'when app/views/ does not exist' do
      it 'returns an empty array' do
        units = described_class.new.extract_all
        expect(units).to eq([])
      end
    end

    context 'when app/views/ is empty' do
      before { FileUtils.mkdir_p(File.join(tmp_dir, 'app/views')) }

      it 'returns an empty array' do
        units = described_class.new.extract_all
        expect(units).to eq([])
      end
    end

    context 'with ERB templates' do
      before do
        create_file('app/views/users/index.html.erb', users_index_content)
        create_file('app/views/users/show.html.erb', users_show_content)
        create_file('app/views/users/_user.html.erb', user_partial_content)
      end

      it 'returns one unit per template' do
        units = described_class.new.extract_all
        expect(units.size).to eq(3)
      end

      it 'produces units with type :view_template' do
        units = described_class.new.extract_all
        expect(units.map(&:type)).to all(eq(:view_template))
      end

      it 'uses relative path as identifier' do
        units = described_class.new.extract_all
        identifiers = units.map(&:identifier)
        expect(identifiers).to include('users/index.html.erb')
      end

      it 'sets namespace from directory structure' do
        units = described_class.new.extract_all
        index_unit = units.find { |u| u.identifier == 'users/index.html.erb' }
        expect(index_unit.namespace).to eq('users')
      end

      it 'detects template_engine as erb' do
        units = described_class.new.extract_all
        index_unit = units.find { |u| u.identifier == 'users/index.html.erb' }
        expect(index_unit.metadata[:template_engine]).to eq('erb')
      end

      it 'detects is_partial correctly' do
        units = described_class.new.extract_all
        partial = units.find { |u| u.identifier == 'users/_user.html.erb' }
        non_partial = units.find { |u| u.identifier == 'users/index.html.erb' }
        expect(partial.metadata[:is_partial]).to be true
        expect(non_partial.metadata[:is_partial]).to be false
      end

      it 'sets file_path to absolute path' do
        units = described_class.new.extract_all
        index_unit = units.find { |u| u.identifier == 'users/index.html.erb' }
        expect(index_unit.file_path).to end_with('app/views/users/index.html.erb')
      end

      it 'preserves source_code' do
        units = described_class.new.extract_all
        index_unit = units.find { |u| u.identifier == 'users/index.html.erb' }
        expect(index_unit.source_code).to include('<h1>Users</h1>')
      end
    end

    context 'with render calls' do
      before do
        create_file('app/views/posts/show.html.erb', render_content)
      end

      it 'extracts rendered partials' do
        units = described_class.new.extract_all
        unit = units.first
        expect(unit.metadata[:partials_rendered]).to include('comments/comment')
        expect(unit.metadata[:partials_rendered]).to include('shared/sidebar')
      end

      it 'creates dependencies for rendered partials' do
        units = described_class.new.extract_all
        deps = units.first.dependencies
        render_deps = deps.select { |d| d[:via] == :render }
        targets = render_deps.map { |d| d[:target] }
        expect(targets).to include('comments/_comment.html.erb')
        expect(targets).to include('shared/_sidebar.html.erb')
      end
    end

    context 'with instance variables' do
      before do
        create_file('app/views/articles/index.html.erb', ivar_content)
      end

      it 'extracts instance variables' do
        units = described_class.new.extract_all
        unit = units.first
        expect(unit.metadata[:instance_variables]).to contain_exactly('@articles', '@current_user')
      end
    end

    context 'with helper calls' do
      before do
        create_file('app/views/products/show.html.erb', helper_content)
      end

      it 'detects common Rails helpers' do
        units = described_class.new.extract_all
        unit = units.first
        expect(unit.metadata[:helpers_called]).to include('link_to')
        expect(unit.metadata[:helpers_called]).to include('image_tag')
        expect(unit.metadata[:helpers_called]).to include('number_to_currency')
      end
    end

    context 'with controller inference' do
      before do
        stub_const('ActionController::Base', Class.new)
        stub_const('Admin::UsersController', Class.new(ActionController::Base))
        create_file('app/views/admin/users/index.html.erb', '<h1>Admin Users</h1>')
      end

      it 'infers controller from directory path' do
        units = described_class.new.extract_all
        deps = units.first.dependencies
        controller_dep = deps.find { |d| d[:via] == :view_render }
        expect(controller_dep[:target]).to eq('Admin::UsersController')
      end

      it 'sets namespace for nested directories' do
        units = described_class.new.extract_all
        expect(units.first.namespace).to eq('admin/users')
      end
    end

    context 'with files no registered engine handles mixed in' do
      before do
        create_file('app/views/home/index.html.erb', '<h1>Home</h1>')
        create_file('app/views/home/show.html.slim', 'h1 Show')
      end

      it 'only processes files a registered engine handles' do
        units = described_class.new.extract_all
        expect(units.size).to eq(1)
        expect(units.first.identifier).to eq('home/index.html.erb')
      end
    end

    context 'with empty template' do
      before do
        create_file('app/views/empty/index.html.erb', '')
      end

      it 'extracts the template with empty metadata' do
        units = described_class.new.extract_all
        unit = units.first
        expect(unit.metadata[:partials_rendered]).to eq([])
        expect(unit.metadata[:instance_variables]).to eq([])
        expect(unit.metadata[:helpers_called]).to eq([])
      end
    end

    context 'when file read fails' do
      before do
        create_file('app/views/broken/index.html.erb', 'content')
      end

      it 'skips the file and returns empty array' do
        allow(Woods::SourceFile).to receive(:read_contained).and_call_original
        allow(Woods::SourceFile).to receive(:read_contained).with(
          a_string_matching(%r{app/views/broken/index\.html\.erb}),
          anything
        ).and_raise(Errno::EACCES)

        units = described_class.new.extract_all
        expect(units).to eq([])
      end
    end

    context 'with .erb files (no .html prefix)' do
      before do
        create_file('app/views/mailers/welcome.erb', '<p>Welcome!</p>')
      end

      it 'handles .erb files without .html prefix' do
        units = described_class.new.extract_all
        expect(units.size).to eq(1)
        expect(units.first.identifier).to eq('mailers/welcome.erb')
      end
    end

    context 'with render :symbol style' do
      before do
        create_file('app/views/orders/show.html.erb', <<~ERB)
          <h1>Order</h1>
          <%= render :header %>
        ERB
      end

      it 'extracts symbol-style render calls' do
        units = described_class.new.extract_all
        unit = units.first
        expect(unit.metadata[:partials_rendered]).to include('header')
      end
    end

    context 'with HAML templates' do
      before do
        stub_const('ActionController::Base', Class.new)
        stub_const('WidgetsController', Class.new(ActionController::Base))
        create_file('app/views/widgets/index.html.haml', <<~HAML)
          %h1 Widgets
          - @widgets.each do |widget|
            = render partial: 'widget', locals: { widget: widget }
          = render 'shared/footer'
        HAML
        create_file('app/views/widgets/_widget.html.haml', "%li= link_to widget.name, widget\n")
      end

      let(:index_unit) { described_class.new.extract_all.find { |u| u.identifier == 'widgets/index.html.haml' } }

      it 'extracts one view_template unit per HAML file' do
        identifiers = described_class.new.extract_all.map(&:identifier)
        expect(identifiers).to contain_exactly('widgets/index.html.haml', 'widgets/_widget.html.haml')
      end

      it 'records haml as the template engine' do
        expect(index_unit.metadata[:template_engine]).to eq('haml')
      end

      it 'records partials, instance variables, and helpers' do
        expect(index_unit.metadata).to include(
          partials_rendered: contain_exactly('widget', 'shared/footer'),
          instance_variables: ['@widgets'],
          helpers_called: ['render']
        )
      end

      it 'creates render edges to the HAML partials and a view_render edge to the controller' do
        deps = index_unit.dependencies
        expect(deps).to include(
          { type: :view_template, target: 'widgets/_widget.html.haml', via: :render },
          { type: :view_template, target: 'shared/_footer.html.haml', via: :render },
          { type: :controller, target: 'WidgetsController', via: :view_render }
        )
      end
    end

    context 'with jbuilder templates' do
      before do
        create_file('app/views/api/widgets/index.json.jbuilder', <<~RUBY)
          json.array! @widgets, partial: 'api/widgets/widget', as: :widget
          json.meta do
            json.partial! versioned_template_path(:meta), ledger: @ledger
            json.partial! @order.customer
          end
        RUBY
        create_file('app/views/api/widgets/_widget.json.jbuilder', "json.id widget.id\n")
        create_file('app/views/api/widgets/_widget.html.erb', '<p><%= widget.name %></p>')
      end

      let(:units) { described_class.new.extract_all }
      let(:index_unit) { units.find { |u| u.identifier == 'api/widgets/index.json.jbuilder' } }

      it 'records jbuilder as the template engine' do
        expect(index_unit.metadata[:template_engine]).to eq('jbuilder')
      end

      it 'records literal partials and instance variables' do
        expect(index_unit.metadata).to include(
          partials_rendered: ['api/widgets/widget'],
          instance_variables: %w[@ledger @order @widgets]
        )
      end

      it 'records runtime-built partial references as metadata, not edges' do
        expect(index_unit.metadata[:unresolved_partials]).to eq(
          [{ kind: 'helper', name: 'versioned_template_path' }, { kind: 'object', name: '@order.customer' }]
        )
        render_targets = index_unit.dependencies.select { |d| d[:via] == :render }.map { |d| d[:target] }
        expect(render_targets).to eq(['api/widgets/_widget.json.jbuilder'])
      end

      it 'leaves unresolved_partials out of metadata when there are none' do
        erb_partial = units.find { |u| u.identifier == 'api/widgets/_widget.html.erb' }
        expect(erb_partial.metadata).not_to have_key(:unresolved_partials)
      end
    end

    context 'with interpolated partial names' do
      before do
        create_file('app/views/api/receipts/show.json.jbuilder', <<~'RUBY')
          json.partial! "api/receipts/_#{@order.kind}", order: @order
          json.partial! 'api/receipts/total', order: @order
        RUBY
        create_file('app/views/ledgers/show.html.erb', <<~'ERB')
          <%= render "ledgers/#{@ledger.kind}_row" %>
        ERB
        create_file('app/views/widgets/show.html.haml', <<~'HAML')
          = render partial: "widgets/#{@widget.style}"
        HAML
      end

      let(:units) { described_class.new.extract_all }

      def unit_for(identifier)
        units.find { |u| u.identifier == identifier }
      end

      def render_targets(unit)
        unit.dependencies.select { |d| d[:via] == :render }.map { |d| d[:target] }
      end

      it 'records an interpolated jbuilder partial as unresolved and creates no edge for it' do
        unit = unit_for('api/receipts/show.json.jbuilder')
        expect(unit.metadata[:unresolved_partials])
          .to eq([{ kind: 'interpolation', name: "api/receipts/_\#{@order.kind}" }])
        expect(unit.metadata[:partials_rendered]).to eq(['api/receipts/total'])
        expect(render_targets(unit)).to eq(['api/receipts/_total.json.jbuilder'])
      end

      it 'records interpolated ERB and HAML partials as unresolved and creates no edge for them' do
        erb = unit_for('ledgers/show.html.erb')
        haml = unit_for('widgets/show.html.haml')
        expect(erb.metadata[:unresolved_partials])
          .to eq([{ kind: 'interpolation', name: "ledgers/\#{@ledger.kind}_row" }])
        expect(haml.metadata[:unresolved_partials])
          .to eq([{ kind: 'interpolation', name: "widgets/\#{@widget.style}" }])
        expect(render_targets(erb) + render_targets(haml)).to be_empty
      end
    end

    context 'with a partial rendered across engines' do
      before do
        create_file('app/views/layouts/application.html.erb', "<%= render 'shared/banner' %>\n<%= yield %>")
        create_file('app/views/shared/_banner.html.haml', "%div.banner= @ledger.name\n")
      end

      it 'points the ERB render edge at the existing HAML partial' do
        layout = described_class.new.extract_all.find { |u| u.identifier == 'layouts/application.html.erb' }
        render_targets = layout.dependencies.select { |d| d[:via] == :render }.map { |d| d[:target] }
        expect(render_targets).to eq(['shared/_banner.html.haml'])
      end
    end

    context 'with layouts directory' do
      before do
        create_file('app/views/layouts/application.html.erb', <<~ERB)
          <html>
          <body><%= yield %></body>
          </html>
        ERB
      end

      it 'does not infer controller for layout templates' do
        units = described_class.new.extract_all
        deps = units.first.dependencies
        controller_dep = deps.find { |d| d[:via] == :view_render }
        expect(controller_dep).to be_nil
      end
    end
  end

  describe 'render template:' do
    def render_targets(identifier)
      unit = described_class.new.extract_all.find { |u| u.identifier == identifier }
      unit.dependencies.select { |d| d[:via] == :render }.map { |d| d[:target] }
    end

    it 'records a render edge to the template it names' do
      create_file('app/views/layouts/storefront.html.haml', "= render template: 'layouts/chrome'\n")
      create_file('app/views/layouts/chrome.html.haml', "= yield\n")

      expect(render_targets('layouts/storefront.html.haml')).to eq(['layouts/chrome.html.haml'])
    end

    it 'records no edge when no file holds the template' do
      create_file('app/views/layouts/storefront.html.haml', "= render template: 'layouts/missing'\n")

      expect(render_targets('layouts/storefront.html.haml')).to eq([])
    end
  end

  describe 'relative partials through controller view prefixes' do
    before do
      stub_const('ActionController::Base', Class.new)
      stub_const('ProfileController', Class.new(ActionController::Base))
      stub_const('Profile::PasswordController', Class.new(ProfileController) do
        def self._prefixes
          %w[profile/password profile application]
        end
      end)
      create_file('app/views/profile/password/edit.html.haml', "= render 'show'\n")
    end

    def render_targets(identifier)
      unit = described_class.new.extract_all.find { |u| u.identifier == identifier }
      unit.dependencies.select { |d| d[:via] == :render }.map { |d| d[:target] }
    end

    it "finds the partial under a parent controller's prefix" do
      create_file('app/views/profile/_show.html.haml', '%p show')
      expect(render_targets('profile/password/edit.html.haml')).to eq(['profile/_show.html.haml'])
    end

    it 'prefers the earlier prefix when several prefixes hold the partial' do
      create_file('app/views/profile/_show.html.haml', '%p show')
      create_file('app/views/application/_show.html.haml', '%p app')
      expect(render_targets('profile/password/edit.html.haml')).to eq(['profile/_show.html.haml'])
    end

    it "keeps the template's own directory first" do
      create_file('app/views/profile/password/_show.html.haml', '%p own')
      create_file('app/views/profile/_show.html.haml', '%p parent')
      expect(render_targets('profile/password/edit.html.haml')).to eq(['profile/password/_show.html.haml'])
    end

    it 'falls back to application/ for a template with no controller' do
      create_file('app/views/layouts/application.html.haml', "= render 'flash_messages'\n= yield\n")
      create_file('app/views/application/_flash_messages.html.haml', '%div flash')
      expect(render_targets('layouts/application.html.haml')).to eq(['application/_flash_messages.html.haml'])
    end

    it 'does not walk prefixes for a partial name that has a directory' do
      create_file('app/views/profile/password/show.html.haml', "= render 'cards/show'\n")
      create_file('app/views/application/_show.html.haml', '%p app')
      expect(render_targets('profile/password/show.html.haml')).to eq(['cards/_show.html.haml'])
    end

    it 'records no edge, and the name as unresolved, when no prefix holds the partial' do
      unit = described_class.new.extract_all.find { |u| u.identifier == 'profile/password/edit.html.haml' }

      expect(unit.dependencies.select { |d| d[:via] == :render }).to eq([])
      expect(unit.metadata[:unresolved_partials]).to eq([{ kind: 'caller_prefix', name: 'show', candidates: [] }])
    end
  end

  describe 'partial locals (woods#798)' do
    def unit_for(identifier)
      described_class.new.extract_all.find { |u| u.identifier == identifier }
    end

    before do
      create_file('app/views/posts/show.html.erb', <<~ERB)
        <h1><%= @post.title %></h1>
        <%= render "posts/card", post: @post, compact: true %>
      ERB
      create_file('app/views/posts/index.html.erb', <<~ERB)
        <%= render partial: "posts/card", collection: @posts, as: :post %>
      ERB
      create_file('app/views/posts/_card.html.erb', <<~ERB)
        <%# locals: (post:, compact: false) %>
        <article><%= link_to post.title, post %></article>
      ERB
    end

    it 'records each literal partial render with the locals it passes and its render-edge target' do
      expect(unit_for('posts/show.html.erb').metadata[:partial_renders]).to eq(
        [{ partial: 'posts/card', target: 'posts/_card.html.erb', locals: %w[post compact], implicit_local: nil,
           dynamic_locals: false, line: 2 }]
      )
      expect(unit_for('posts/index.html.erb').metadata[:partial_renders].first)
        .to include(target: 'posts/_card.html.erb', locals: [], implicit_local: 'post')
    end

    it 'records what a partial reads and declares, and nothing of the kind on a page' do
      card = unit_for('posts/_card.html.erb').metadata
      expect(card.slice(:locals_read, :locals_read_dynamic, :locals_declared))
        .to eq(locals_read: ['post'], locals_read_dynamic: false,
               locals_declared: { required: ['post'], optional: ['compact'], any: false })
      expect(unit_for('posts/show.html.erb').metadata).not_to have_key(:locals_read)
    end

    it 'publishes nothing for an engine that does not read locals' do
      create_file('app/views/posts/edit.html.haml', "= render 'posts/card', post: @post\n")
      expect(unit_for('posts/edit.html.haml').metadata).not_to have_key(:partial_renders)
    end
  end

  describe 'partial locals through controller view prefixes (woods#798)' do
    before do
      stub_const('ActionController::Base', Class.new)
      stub_const('ProfileController', Class.new(ActionController::Base))
      stub_const('Profile::PasswordController', Class.new(ProfileController) do
        def self._prefixes
          %w[profile/password profile application]
        end
      end)
      create_file('app/views/profile/password/edit.html.erb', "<%= render 'show', user: @user %>\n")
    end

    def edit_renders
      described_class.new.extract_all.find { |u| u.identifier == 'profile/password/edit.html.erb' }
                     .metadata[:partial_renders]
    end

    it 'follows the render edge to the partial a caller prefix resolves' do
      create_file('app/views/profile/_show.html.erb', '<p><%= user.name %></p>')
      expect(edit_renders.map { |r| r.slice(:partial, :target, :locals) })
        .to eq([{ partial: 'show', target: 'profile/_show.html.erb', locals: ['user'] }])
    end

    it 'leaves the target empty when no prefix holds the partial' do
      expect(edit_renders.map { |r| r.slice(:partial, :target) }).to eq([{ partial: 'show', target: nil }])
    end
  end

  describe 'view_render edges' do
    before { stub_const('ActionController::Base', Class.new) }

    def view_render_deps(identifier)
      unit = described_class.new.extract_all.find { |u| u.identifier == identifier }
      unit.dependencies.select { |d| d[:via] == :view_render }
    end

    it 'links a template to the controller its directory names when that controller exists' do
      stub_const('Ledgers::EntriesController', Class.new(ActionController::Base))
      create_file('app/views/ledgers/entries/index.html.erb', '<h1>Entries</h1>')
      expect(view_render_deps('ledgers/entries/index.html.erb'))
        .to eq([{ type: :controller, target: 'Ledgers::EntriesController', via: :view_render }])
    end

    it 'links an ActionController::API controller' do
      stub_const('ActionController::API', Class.new)
      stub_const('Api::WidgetsController', Class.new(ActionController::API))
      create_file('app/views/api/widgets/show.json.jbuilder', 'json.id 1')
      expect(view_render_deps('api/widgets/show.json.jbuilder'))
        .to eq([{ type: :controller, target: 'Api::WidgetsController', via: :view_render }])
    end

    it 'emits no edge when no controller constant exists for the directory' do
      create_file('app/views/shared/svg/_icon.html.haml', '%svg')
      expect(view_render_deps('shared/svg/_icon.html.haml')).to be_empty
    end

    it 'does not fall back to a top-level controller sharing the last name segment' do
      stub_const('Shared', Module.new)
      stub_const('SvgController', Class.new(ActionController::Base))
      create_file('app/views/shared/svg/_icon.html.haml', '%svg')
      expect(view_render_deps('shared/svg/_icon.html.haml')).to be_empty
    end

    it 'emits no edge when the constant is not a controller' do
      stub_const('ShipmentsController', Class.new)
      create_file('app/views/shipments/index.html.erb', '<h1>Shipments</h1>')
      expect(view_render_deps('shipments/index.html.erb')).to be_empty
    end

    it 'links a mailer view to its mailer class' do
      stub_const('ActionMailer::Base', Class.new)
      stub_const('ReceiptMailer', Class.new(ActionMailer::Base))
      create_file('app/views/receipt_mailer/sent.html.erb', '<p>Sent</p>')
      expect(view_render_deps('receipt_mailer/sent.html.erb'))
        .to eq([{ type: :mailer, target: 'ReceiptMailer', via: :view_render }])
    end
  end

  # ── Navigation dependencies ──────────────────────────────────────────

  describe 'navigation dependencies' do
    let(:nav_extractor) do
      posts_route = double('Route',
                           defaults: { controller: 'posts', action: 'index' },
                           path: double(spec: double(to_s: '/posts(.:format)')),
                           verb: 'GET')
      users_route = double('Route',
                           defaults: { controller: 'users', action: 'index' },
                           path: double(spec: double(to_s: '/users(.:format)')),
                           verb: 'GET')
      named_routes = { posts: posts_route, users: users_route }
      routes_double = double('Routes', named_routes: named_routes)
      app_double = double('Application', routes: routes_double)
      stub_const('Rails', double('Rails', root: rails_root, logger: logger, application: app_double))
      described_class.new
    end

    before do
      Woods.configure unless Woods.configuration
      allow(Woods.configuration).to receive(:extract_navigation_edges).and_return(true)
    end

    it 'extracts link_to navigation edges via _path helpers' do
      create_file('app/views/home/index.html.erb', <<~ERB)
        <h1>Home</h1>
        <%= link_to "Posts", posts_path %>
      ERB

      units = nav_extractor.extract_all
      deps = units.first.dependencies
      nav_deps = deps.select { |d| d[:via] == :link_to }
      expect(nav_deps).to include(a_hash_including(target: 'PostsController'))
    end

    it 'extracts multiple navigation targets' do
      create_file('app/views/home/index.html.erb', <<~ERB)
        <%= link_to "Posts", posts_path %>
        <%= link_to "Users", users_path %>
      ERB

      units = nav_extractor.extract_all
      deps = units.first.dependencies
      nav_targets = deps.select { |d| d[:via] == :link_to }.map { |d| d[:target] }
      expect(nav_targets).to contain_exactly('PostsController', 'UsersController')
    end

    it 'extracts link_to navigation edges from a HAML template' do
      create_file('app/views/home/index.html.haml', <<~HAML)
        = link_to t('home.posts'),
          posts_path,
          class: 'nav'
      HAML

      nav_deps = nav_extractor.extract_all.first.dependencies.select { |d| d[:via] == :link_to }
      expect(nav_deps).to eq([{ type: :controller, target: 'PostsController', via: :link_to }])
    end

    it 'returns no navigation edges when config is disabled' do
      allow(Woods.configuration).to receive(:extract_navigation_edges).and_return(false)
      create_file('app/views/home/index.html.erb', '<%= link_to "Posts", posts_path %>')

      units = nav_extractor.extract_all
      deps = units.first.dependencies
      nav_deps = deps.select { |d| d[:via] == :link_to }
      expect(nav_deps).to be_empty
    end

    it 'skips unresolvable helpers' do
      create_file('app/views/home/index.html.erb', '<%= link_to "X", unknown_path %>')

      units = nav_extractor.extract_all
      deps = units.first.dependencies
      nav_deps = deps.select { |d| d[:via] == :link_to }
      expect(nav_deps).to be_empty
    end

    it 'deduplicates repeated candidates that resolve to the same (controller, via) pair' do
      create_file('app/views/home/index.html.erb', <<~ERB)
        <%= link_to "Posts A", posts_path %>
        <%= link_to "Posts B", posts_path %>
        <%= link_to "Posts C", posts_url %>
      ERB

      units = nav_extractor.extract_all
      link_to_deps = units.first.dependencies.select { |d| d[:via] == :link_to }
      # Three references all resolve to PostsController — orchestrator
      # collapses them so we exercise the seen.include?(key) branch.
      expect(link_to_deps.map { |d| d[:target] }).to eq(['PostsController'])
    end
  end

  # ── Form dependencies ──────────────────────────────────────────────

  describe 'form dependencies' do
    let(:form_extractor) do
      posts_route = double('Route',
                           defaults: { controller: 'posts', action: 'create' },
                           path: double(spec: double(to_s: '/posts(.:format)')),
                           verb: 'POST')
      named_routes = { posts: posts_route }
      routes_double = double('Routes', named_routes: named_routes)
      app_double = double('Application', routes: routes_double)
      stub_const('Rails', double('Rails', root: rails_root, logger: logger, application: app_double))
      described_class.new
    end

    before do
      Woods.configure unless Woods.configuration
      allow(Woods.configuration).to receive(:extract_navigation_edges).and_return(true)
    end

    it 'extracts form_with targeting a route helper' do
      create_file('app/views/posts/new.html.erb', <<~ERB)
        <%= form_with url: posts_path do |f| %>
          <%= f.text_field :title %>
          <%= f.submit %>
        <% end %>
      ERB

      units = form_extractor.extract_all
      deps = units.first.dependencies
      form_deps = deps.select { |d| d[:via] == :form_action }
      expect(form_deps).to include(a_hash_including(target: 'PostsController'))
    end

    it 'publishes each route helper the template calls with its action (woods#795)' do
      create_file('app/views/posts/new.html.erb', <<~ERB)
        <%= form_with url: posts_path do |f| %>
          <%= f.submit %>
        <% end %>
      ERB

      references = form_extractor.extract_all.first.metadata[:route_helper_references]
      expect(references).to contain_exactly(
        { helper: 'posts_path', route_name: 'posts', controller: 'PostsController', action: 'create',
          verb: 'POST', path: '/posts', via: 'form_action' },
        { helper: 'posts_path', route_name: 'posts', controller: 'PostsController', action: 'create',
          verb: 'POST', path: '/posts', via: 'link_to' }
      )
    end

    it 'extracts form_for targeting a route helper' do
      create_file('app/views/posts/new.html.erb', <<~ERB)
        <%= form_for @post, url: posts_path do |f| %>
          <%= f.text_field :title %>
        <% end %>
      ERB

      units = form_extractor.extract_all
      deps = units.first.dependencies
      form_deps = deps.select { |d| d[:via] == :form_action }
      expect(form_deps).to include(a_hash_including(target: 'PostsController'))
    end

    it 'extracts multi-line form_with calls' do
      create_file('app/views/posts/new.html.erb', <<~ERB)
        <%= form_with model: @post,
                      url: posts_path do |f| %>
          <%= f.text_field :title %>
          <%= f.submit %>
        <% end %>
      ERB

      units = form_extractor.extract_all
      deps = units.first.dependencies
      form_deps = deps.select { |d| d[:via] == :form_action }
      expect(form_deps).to include(a_hash_including(target: 'PostsController'))
    end

    it 'extracts a HAML form_with continued over comma-terminated lines' do
      create_file('app/views/posts/new.html.haml', <<~HAML)
        = form_with model: @post,
          url: posts_path do |f|
          = f.submit
      HAML

      form_deps = form_extractor.extract_all.first.dependencies.select { |d| d[:via] == :form_action }
      expect(form_deps).to eq([{ type: :controller, target: 'PostsController', via: :form_action }])
    end

    it 'returns no form edges when config is disabled' do
      allow(Woods.configuration).to receive(:extract_navigation_edges).and_return(false)
      create_file('app/views/posts/new.html.erb', '<%= form_with url: posts_path do |f| %><% end %>')

      units = form_extractor.extract_all
      deps = units.first.dependencies
      form_deps = deps.select { |d| d[:via] == :form_action }
      expect(form_deps).to be_empty
    end
  end

  describe '#extract_view_template_file' do
    before do
      create_file('app/views/users/edit.html.erb', edit_content)
    end

    it 'extracts a single template file' do
      file_path = File.join(tmp_dir, 'app/views/users/edit.html.erb')
      unit = described_class.new.extract_view_template_file(file_path)
      expect(unit).to be_a(Woods::ExtractedUnit)
      expect(unit.identifier).to eq('users/edit.html.erb')
    end

    it 'returns nil for files no registered engine handles' do
      unit = described_class.new.extract_view_template_file('/fake/app/views/users/edit.html.slim')
      expect(unit).to be_nil
    end
  end

  describe 'frontend references' do
    before do
      create_file('app/javascript/controllers/clipboard_controller.js', '')
      create_file('app/javascript/alpine/index.js', 'Alpine.data("dropdown", () => ({ open: false }))')
      create_file('app/javascript/components/shipment-card.tsx',
                  '@Component({ tag: "x-shipment-card" }) export class ShipmentCard {}')
    end

    it 'links ERB x-data, data-controller and custom element references to their modules' do
      path = create_file('app/views/widgets/show.html.erb', <<~ERB)
        <div x-data="dropdown" data-controller="clipboard gone">
          <x-shipment-card sku="<%= @sku %>"></x-shipment-card>
        </div>
      ERB

      unit = described_class.new.extract_view_template_file(path)

      expect(unit.dependencies).to include(
        { type: :js_module, target: 'app/javascript/alpine/index.js', via: :alpine_data },
        { type: :js_module, target: 'app/javascript/controllers/clipboard_controller.js', via: :stimulus_controller },
        { type: :js_module, target: 'app/javascript/components/shipment-card.tsx', via: :custom_element }
      )
      expect(unit.metadata[:unresolved_frontend_references]).to eq([{ kind: 'stimulus_controller', name: 'gone' }])
    end

    it 'links HAML attribute hashes and element tags' do
      path = create_file('app/views/widgets/index.html.haml', <<~HAML)
        %div{ "x-data" => "dropdown()", data: { controller: "clipboard" } }
          %x-shipment-card{ sku: 1 }
      HAML

      unit = described_class.new.extract_view_template_file(path)

      expect(unit.dependencies.select { |d| d[:type] == :js_module }.map { |d| d[:via] })
        .to eq(%i[alpine_data stimulus_controller custom_element])
    end

    it 'leaves a template without frontend references unchanged' do
      path = create_file('app/views/widgets/plain.html.erb', '<p>plain</p>')

      unit = described_class.new.extract_view_template_file(path)

      expect(unit.dependencies.map { |d| d[:type] }).not_to include(:js_module)
      expect(unit.metadata).not_to include(:unresolved_frontend_references)
    end
  end

  # ──────────────────────────────────────────────────────────────────────
  # Test Content
  # ──────────────────────────────────────────────────────────────────────

  def users_index_content
    <<~ERB
      <h1>Users</h1>
      <% @users.each do |user| %>
        <%= render partial: 'user', locals: { user: user } %>
      <% end %>
    ERB
  end

  def users_show_content
    <<~ERB
      <h1><%= @user.name %></h1>
      <p><%= @user.email %></p>
    ERB
  end

  def user_partial_content
    <<~ERB
      <div class="user">
        <span><%= user.name %></span>
        <%= link_to 'View', user_path(user) %>
      </div>
    ERB
  end

  def render_content
    <<~ERB
      <h1><%= @post.title %></h1>
      <%= render partial: 'comments/comment', collection: @comments %>
      <%= render 'shared/sidebar' %>
    ERB
  end

  def ivar_content
    <<~ERB
      <h1>Articles</h1>
      <% @articles.each do |article| %>
        <p><%= article.title %></p>
      <% end %>
      <p>Logged in as: <%= @current_user.name %></p>
    ERB
  end

  def helper_content
    <<~ERB
      <h1><%= @product.name %></h1>
      <%= link_to 'Back', products_path %>
      <%= image_tag @product.photo_url %>
      <p>Price: <%= number_to_currency @product.price %></p>
    ERB
  end

  def edit_content
    <<~ERB
      <h1>Edit User</h1>
      <%= form_for @user do |f| %>
        <%= f.text_field :name %>
        <%= f.submit %>
      <% end %>
    ERB
  end
end
