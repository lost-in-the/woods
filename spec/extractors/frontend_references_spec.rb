# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'fileutils'
require 'woods'
require 'woods/extracted_unit'
require 'woods/extractors/frontend_references'

RSpec.describe Woods::Extractors::FrontendReferences do
  def scan(source)
    Woods::Extractors::FrontendReferences::Scanner.scan(source)
  end

  describe 'Scanner' do
    it 'reads x-data names from HTML attributes, with and without arguments' do
      source = <<~ERB
        <div x-data="dropdown"></div>
        <div x-data='productSelector({ "sku": "<%= sku %>" })'></div>
        <div x-data="  toggle()  "></div>
        <div x-data="{ open: false }"></div>
        <div x-data></div>
        <div x-data="<%= dynamic %>"></div>
        <div x-data="$store.cart"></div>
        <div x-data="Widgets.picker()"></div>
      ERB

      expect(scan(source)['alpine_data']).to eq(%w[dropdown productSelector toggle])
    end

    it 'records no name for an anonymous Alpine scope' do
      source = <<~TEXT
        <div x-data="true"></div>
        <div x-data='false'></div>
        <div x-data="null"></div>
        <div x-data="this"></div>
        <div x-data="undefined"></div>
        <div x-data></div>
        <div x-data="{ open: false }"></div>
        div("x-data": true, class: "panel")
        div("x-data": "true")
        div(x_data: "new Widget()")
        %div{ "x-data" => "  true  " }
        <div x-data="picker"></div>
      TEXT

      expect(scan(source)['alpine_data']).to eq(%w[picker])
    end

    it 'reads x-data from Ruby hash and keyword forms, but not from an assignment' do
      source = <<~RUBY
        div("x-data": "dropdown")
        div(x_data: "picker({ id: \#{id} })")
        tag.div "x-data" => 'legacy()'
        %div{ :"x-data" => "hamlish" }
        x_data = "notAReference"
        max_data: "alsoNot"
      RUBY

      expect(scan(source)['alpine_data']).to eq(%w[dropdown hamlish legacy picker])
    end

    it 'reads every Stimulus controller in a data-controller attribute' do
      source = <<~ERB
        <div data-controller="clipboard ledgers--line-item"></div>
        <div data-controller='toggle'></div>
        <div data-controller="<%= name %> static"></div>
        <div metadata-controller="nope"></div>
      ERB

      expect(scan(source)['stimulus_controller']).to eq(%w[clipboard ledgers--line-item static toggle])
    end

    it 'reads Stimulus controllers from Ruby keyword and data-hash forms' do
      source = <<~RUBY
        div(data_controller: "clipboard")
        div("data-controller" => "legacy")
        div(data: { turbo: false, controller: "toggle picker" })
        div(data: { "controller" => "quoted" })
        div(data: { :controller => 'rocket' })
        = link_to "Widgets", data: { action: "x", params: { controller: "nested" } }
      RUBY

      expect(scan(source)['stimulus_controller']).to eq(%w[clipboard legacy picker quoted rocket toggle])
    end

    it 'discards each ERB-interpolated token and keeps its literal siblings' do
      source = <<~ERB
        <div data-controller="clipboard admin<%= suffix %> <%= prefix %>panel compact<%= key %>mode
          <%= name %> picker"></div>
      ERB

      expect(scan(source)['stimulus_controller']).to eq(%w[clipboard picker])
    end

    it 'skips nested braces and quoted braces in Ruby controller interpolations' do
      source = <<~'RUBY'
        div(data_controller: "clipboard prefix#{names.map { |name| name }}")
        div(data: { controller: "#{ { key: '} false-name fragment' }.fetch(:key) }suffix picker" })
      RUBY

      expect(scan(source)['stimulus_controller']).to eq(%w[clipboard picker])
    end

    it 'keeps preceding literal names when a controller interpolation is left open' do
      source = <<~'TEXT'
        <div data-controller="clipboard prefix<%= unfinished ignored"></div>
        %div{ data: { controller: "picker prefix#{names.map { |name| name } ignored" } }
        %div{ data: { controller: "toggle prefix#{'unclosed } discarded" } }
      TEXT

      expect(scan(source)['stimulus_controller']).to eq(%w[clipboard picker toggle])
    end

    it 'does not read a routing controller option as a Stimulus controller' do
      source = <<~RUBY
        link_to "Widgets", controller: "widgets", action: "index"
        url_for({ controller: "ledgers" })
        data_controller = "local"
      RUBY

      expect(scan(source)['stimulus_controller']).to eq([])
    end

    it 'reads custom element tags from HTML, HAML and Phlex element registration' do
      source = <<~TEXT
        <x-shipment-card sku="1"></x-shipment-card>
        <turbo-frame id="a">
          %x-ledger-row{ id: 1 }
        register_element :x_widget_badge
        register_element(:plain)
        <div class="not-a-tag"><%= a <b-c %></div>
        50%x-not-haml
      TEXT

      expect(scan(source)['custom_element']).to eq(%w[b-c turbo-frame x-ledger-row x-shipment-card x-widget-badge])
    end

    it 'returns sorted, unique names and empty lists for plain source' do
      expect(scan(%(<i x-data="b"></i><i x-data="a"></i><i x-data="b"></i>))['alpine_data']).to eq(%w[a b])
      expect(scan('class Plain; end')).to eq('alpine_data' => [], 'stimulus_controller' => [], 'custom_element' => [])
    end
  end

  describe '#apply_frontend_references' do
    let(:host) do
      Class.new do
        include Woods::Extractors::FrontendReferences

        attr_writer :frontend_registry
      end.new
    end

    let(:unit) do
      Woods::ExtractedUnit.new(type: :view_template, identifier: 'widgets/show.html.erb', file_path: nil).tap do |u|
        u.metadata = { template_engine: 'erb' }
        u.dependencies = [{ type: :controller, target: 'WidgetsController', via: :view_render }]
      end
    end

    before do
      require 'woods/extractors/js_module_registry'
      host.frontend_registry = Woods::Extractors::JsModuleRegistry.build(
        { 'app/javascript/controllers/clipboard_controller.js' => '',
          'app/javascript/alpine.js' => 'Alpine.data("dropdown", () => ({}))',
          'app/javascript/card.tsx' => '@Component({ tag: "x-shipment-card" }) export class Card {}' },
        directories: %w[app/javascript]
      )
    end

    it 'adds an edge per resolved name and records the unresolved ones' do
      host.apply_frontend_references(unit, <<~ERB)
        <div x-data="dropdown" data-controller="clipboard missing"></div>
        <x-shipment-card></x-shipment-card><turbo-frame></turbo-frame>
        <div x-data="unknownData()"></div>
      ERB

      expect(unit.dependencies).to eq(
        [{ type: :controller, target: 'WidgetsController', via: :view_render },
         { type: :js_module, target: 'app/javascript/alpine.js', via: :alpine_data },
         { type: :js_module, target: 'app/javascript/controllers/clipboard_controller.js', via: :stimulus_controller },
         { type: :js_module, target: 'app/javascript/card.tsx', via: :custom_element }]
      )
      expect(unit.metadata[:unresolved_frontend_references]).to eq(
        [{ kind: 'alpine_data', name: 'unknownData' }, { kind: 'stimulus_controller', name: 'missing' },
         { kind: 'custom_element', name: 'turbo-frame' }]
      )
    end

    it 'records sorted, unique action descriptors even without controller declarations' do
      host.apply_frontend_references(unit, <<~ERB)
        <button data-action="resize@window->missing#update clipboard#copy
            keydown.ctrl+a->clipboard#selectAll:prevent:!passive clipboard#copy"></button>
      ERB

      expect(unit.metadata[:stimulus_actions]).to eq(
        [{ descriptor: 'clipboard#copy', controller: 'clipboard', method: 'copy',
           module: 'app/javascript/controllers/clipboard_controller.js' },
         { descriptor: 'keydown.ctrl+a->clipboard#selectAll:prevent:!passive', controller: 'clipboard',
           method: 'selectAll', module: 'app/javascript/controllers/clipboard_controller.js' },
         { descriptor: 'resize@window->missing#update', controller: 'missing', method: 'update', module: nil }]
      )
      expect(unit.dependencies).to eq([{ type: :controller, target: 'WidgetsController', via: :view_render }])
      expect(unit.metadata).not_to have_key(:unresolved_frontend_references)
    end

    it 'reads action attributes in HAML and literal Ruby data keys' do
      host.apply_frontend_references(unit, <<~SOURCE)
        %button(data-action='clipboard#paste')
        %button{ data: { :action => 'focus->clipboard#focus' } }
        <%= button_to 'Next', data: { "action" => 'click->clipboard#next' } %>
        div(data_action: "clipboard#reset")
        div("data-action": "clipboard#back")
        div("data" => { "action": "clipboard#forward" })
      SOURCE

      expect(unit.metadata[:stimulus_actions].map { |action| action[:method] }).to eq(
        %w[next back forward paste reset focus]
      )
    end

    it 'ignores action examples inside a tooltip and keeps the following attribute' do
      host.apply_frontend_references(unit, <<~HTML)
        <button title='1 < 2 click data-action="ghost#fake" now' data-action="clipboard#copy"></button>
        <button title="data-action='ghost#other' here" data-action='clipboard#paste'></button>
      HTML

      expect(unit.metadata[:stimulus_actions].map { |action| action[:method] }).to eq(%w[copy paste])
    end

    it 'keeps direct action keys after quoted braces and escaped quotes' do
      host.apply_frontend_references(unit, <<~'RUBY')
        div(data: { label: "}", action: "clipboard#copy" })
        div(data: { label: "say \"{\"", action: "clipboard#paste" })
      RUBY

      expect(unit.metadata[:stimulus_actions].map { |action| action[:method] }).to eq(%w[copy paste])
    end

    it 'excludes nested call and array arguments from direct data keys' do
      host.apply_frontend_references(unit, <<~RUBY)
        div(data: { link: url_for(controller: "posts", action: "other#fake", id: 1),
                    items: [1, action: "other#nested", extra: 2], action: "clipboard#copy" })
      RUBY

      expect(unit.metadata[:stimulus_actions].map { |action| action[:method] }).to eq(%w[copy])
    end

    it 'keeps literal siblings while discarding tokens containing interpolation' do
      host.apply_frontend_references(unit, <<~'SOURCE')
        <button data-action="clipboard#copy prefix<%= ' whitespace ' %>->clipboard#skip clipboard#cut"></button>
        %button{ data: { action: "clipboard#save #{ { key: " clipboard#fake " }.fetch(:key) }clipboard#skip" } }
        <button data-action="clipboard#copy:<%= prefix %>passive"></button>
        <button data-action="clipboard#before clipboard#<%= method %> clipboard#after"></button>
      SOURCE

      expect(unit.metadata[:stimulus_actions].map { |action| action[:method] }).to eq(%w[after before copy cut save])
    end

    it 'ignores malformed descriptors, computed values and action keys outside the data hash' do
      host.apply_frontend_references(unit, <<~SOURCE)
        <button data-action="clipboard click->clipboard# #copy click->clipboard#copy: clipboard#copy!"></button>
        <button data-action="click->clipboard#copy:! bad->clipboard#copy:stop: other->#copy"></button>
        <button data-action=clipboard#copy></button>
        <button metadata-action="clipboard#copy"></button>
        <%= link_to 'Widgets', action: "clipboard#copy", controller: "widgets" %>
        div(action: "clipboard#copy")
        div(data: { params: { action: "clipboard#copy" }, label: "action: 'clipboard#copy'" })
        div(data: { action: ["clipboard#copy"] })
        div(data: { action: "clipboard#copy" + suffix })
        div(data: { action: "clipboard#copy".freeze })
        div(data: { action: "clipboard#copy"
                     + suffix })
        data_action = "clipboard#copy"
        <button data-action="clipboard#copy
      SOURCE

      expect(unit.metadata).to eq(template_engine: 'erb')
    end

    it 'leaves a unit without frontend references untouched' do
      host.apply_frontend_references(unit, '<p>plain</p>')

      expect(unit.dependencies.size).to eq(1)
      expect(unit.metadata).to eq(template_engine: 'erb')
    end

    it 'scans the sidecar template a component names' do
      Dir.mktmpdir do |root|
        FileUtils.mkdir_p(File.join(root, 'app/components'))
        File.write(File.join(root, 'app/components/widget_component.html.erb'),
                   %(<div data-controller="clipboard" data-action="clipboard#copy" x-data="dropdown"></div>))
        stub_const('Rails', double('Rails', root: Pathname.new(root)))
        unit.metadata[:sidecar_template] = 'app/components/widget_component.html.erb'

        host.apply_frontend_references(unit, <<~RUBY)
          class WidgetComponent < ViewComponent::Base
            def view_template
              div(data_action: "clipboard#copy clipboard#cut")
            end
          end
        RUBY

        expect(unit.metadata[:stimulus_actions].map { |action| action[:method] }).to eq(%w[copy cut])

        expect(unit.dependencies.select { |d| d[:type] == :js_module }.map { |d| d[:via] })
          .to eq(%i[alpine_data stimulus_controller])
      end
    end

    describe 'comments' do
      def unit_at(path)
        Woods::ExtractedUnit.new(type: :view_template, identifier: path, file_path: "/app/#{path}").tap do |u|
          u.metadata = {}
          u.dependencies = []
        end
      end

      def edge_vias(unit)
        unit.dependencies.map { |dep| [dep[:target], dep[:via]] }
      end

      it 'ignores references inside ERB and HAML comments' do
        erb = unit_at('app/views/widgets/show.html.erb')
        host.apply_frontend_references(erb, <<~ERB)
          <%# <div data-controller="clipboard" data-action="clipboard#copy"> %>
          <p></p>
        ERB
        haml = unit_at('app/views/widgets/show.html.haml')
        host.apply_frontend_references(haml, <<~HAML)
          -# %div{ "x-data" => "dropdown" }
            %button(data-action="clipboard#copy")
          %p
        HAML

        expect(erb.dependencies + haml.dependencies).to eq([])
        expect(erb.metadata).to eq({})
      end

      it 'ignores references in Ruby comments but keeps heredoc markup in a component' do
        component = unit_at('app/components/widget_component.rb')
        host.apply_frontend_references(component, <<~RUBY)
          class WidgetComponent < ViewComponent::Base
            # div(data_controller: "clipboard", data_action: "clipboard#fake")
            erb_template <<~ERB
              <div x-data="dropdown" data-action="clipboard#copy"></div>
            ERB
          end
        RUBY

        expect(edge_vias(component)).to eq([['app/javascript/alpine.js', :alpine_data]])
        expect(component.metadata[:stimulus_actions].map { |action| action[:method] }).to eq(['copy'])
      end
    end

    it 'does not duplicate an edge the unit already carries' do
      2.times { host.apply_frontend_references(unit, '<div x-data="dropdown"></div>') }

      expect(unit.dependencies.count { |dep| dep[:via] == :alpine_data }).to eq(1)
    end
  end
end
