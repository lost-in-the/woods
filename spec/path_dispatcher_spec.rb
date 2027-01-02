# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require 'woods/extractor'

RSpec.describe Woods::PathDispatcher do
  subject(:dispatcher) { described_class.new }

  def keys_for(path)
    dispatcher.file_rules_for(path).map(&:extractor_key)
  end

  # The rules name constants of most extractors; one extractor's specs and a
  # resident daemon load the dispatcher without them.
  it 'builds its rules in a process that loaded only the dispatcher' do
    Dir.mktmpdir('woods_dispatcher_only') do |root|
      script = "require 'woods/path_dispatcher'; " \
               "print Woods::PathDispatcher.claiming_key_for('app/services/checkout.rb'); print ' '; " \
               "print Woods::PathDispatcher.new(root: #{root.inspect}).whole_app_keys_for('config/routes.rb').first"
      out, err, status = Open3.capture3(RbConfig.ruby, '-I', File.expand_path('../lib', __dir__), '-e', script)

      expect(status.success?).to be(true), err
      expect(out).to eq('services routes')
    end
  end

  describe '#file_rules_for' do
    it 'routes a service file to the service extractor' do
      expect(keys_for('app/services/checkout.rb')).to eq(%i[services concerns])
    end

    it 'routes every directory a multi-directory extractor claims' do
      Woods::Extractors::ServiceExtractor::SERVICE_DIRECTORIES.each do |dir|
        expect(keys_for("#{dir}/thing.rb")).to include(:services)
      end
    end

    it 'routes a path claimed by two extractors to both' do
      # app/policies is scanned by PolicyExtractor and PunditExtractor alike.
      expect(keys_for('app/policies/post_policy.rb')).to contain_exactly(:policies, :pundit_policies, :concerns)
    end

    it 'routes a nested concern outside the canonical directories' do
      expect(keys_for('app/models/gateway/stripe/concerns/retryable.rb')).to include(:concerns)
    end

    it 'routes an app/models file through the runtime mixin guard as well as PORO and caching' do
      keys = keys_for('app/models/value_object.rb')

      expect(keys).to include(:poros, :caching)
      expect(keys).to include(:concerns)
    end

    # #996 moves a module between families by its runtime answer, not its
    # path. Every path the runtime rule examines must reach the concern
    # family's runtime entry point and the family that owned it before, so a
    # promotion or a demotion is seen from either side.
    {
      'app/models/tracked.rb' => :poros, 'app/controllers/authenticated.rb' => :poros,
      'app/helpers/formatting.rb' => :poros, 'lib/storage/tracked.rb' => nil
    }.each do |path, previous_owner|
      it "routes #{path} to the concern runtime entry point#{" and to #{previous_owner}" if previous_owner}" do
        rules = dispatcher.file_rules_for(path).map { |rule| [rule.extractor_key, rule.method_name] }

        expect(rules).to include(%i[concerns extract_model_mixin_file])
        expect(rules).not_to include(%i[concerns extract_concern_file])
        expect(rules.map(&:first)).to include(previous_owner) if previous_owner
      end
    end

    it 'routes lib changes to a wholesale library re-run, which drops a promoted module' do
      expect(dispatcher.whole_app_keys_for('lib/storage/tracked.rb')).to include(:libs)
    end

    it 'routes a concerns-directory file to the directory rule only' do
      rules = dispatcher.file_rules_for('app/models/concerns/tracked.rb')
                        .map { |rule| [rule.extractor_key, rule.method_name] }

      expect(rules).to include(%i[concerns extract_concern_file])
      expect(rules).not_to include(%i[concerns extract_model_mixin_file])
    end

    it 'keeps concerns out of the PORO extractor' do
      expect(keys_for('app/models/concerns/auditable.rb')).not_to include(:poros)
    end

    it 'routes locale YAML but not locale Ruby' do
      expect(keys_for('config/locales/en.yml')).to eq([:i18n])
      expect(keys_for('config/locales/en.rb')).to be_empty
    end

    it 'routes .rake files only' do
      expect(dispatcher.whole_app_keys_for('lib/tasks/export.rake')).to include(:rake_tasks)
      expect(keys_for('lib/tasks/export.rake')).not_to include(:rake_tasks)
      expect(keys_for('lib/tasks/export.rb')).not_to include(:rake_tasks)
    end

    it 'excludes lib/tasks from the lib extractor and routes generators to it' do
      expect(keys_for('lib/reporting/csv.rb')).to include(:libs)
      expect(keys_for('lib/tasks/export.rb')).not_to include(:libs)
      expect(keys_for('lib/generators/thing/thing_generator.rb')).to include(:libs)
      expect(dispatcher.whole_app_keys_for('lib/generators/thing/thing_generator.rb')).to include(:libs)
    end

    it 'routes boot, seed, deploy and root files to the configuration extractor' do
      %w[config/initializers/redis.rb config/environments/test.rb config/boot.rb config/environment.rb
         config/importmap.rb config/deploy.rb config/deploy/production.rb db/seeds.rb db/seeds/widgets.rb
         Gemfile Rakefile].each do |path|
        expect(keys_for(path)).to include(:configurations), path
      end
      %w[config/routes.rb config/application.rb config/puma.rb config/routes/admin.rb Gemfile.lock
         db/schema.rb].each do |path|
        expect(keys_for(path)).not_to include(:configurations), path
      end
    end

    it 'routes configured YAML to the config file extractor, and never a secret or locale file' do
      %w[config/settings.yml config/settings/production.yml config/sidekiq.yml
         app/data/surveys/nps.yml].each do |path|
        expect(keys_for(path)).to include(:config_files), path
      end
      %w[config/locales/en.yml config/secrets.yml config/credentials/production.yml config/master.key
         .github/workflows/ci.yml spec/fixtures/widgets.yml config/settings.rb].each do |path|
        expect(keys_for(path)).not_to include(:config_files), path
      end
    end

    it 'follows config.config_file_paths at call time' do
      original = Woods.configuration
      Woods.configuration = Woods::Configuration.new
      Woods.configuration.config_file_paths = ['data/**/*.yaml']

      expect(keys_for('data/ledgers/rates.yaml')).to include(:config_files)
      expect(keys_for('config/settings.yml')).not_to include(:config_files)
    ensure
      Woods.configuration = original
    end

    it 're-runs routes wholesale for a draw file, which carries its route_file unit' do
      expect(dispatcher.whole_app_keys_for('config/routes/admin.rb')).to include(:routes)
      expect(Woods::Extractor::EXTRACTOR_KEY_TO_TYPES.fetch(:routes)).to eq(%i[route route_file])
    end

    it 're-runs view templates wholesale when a mailer or controller that may own a view directory changes' do
      expect(dispatcher.whole_app_keys_for('app/mailers/user_mailer.rb')).to include(:view_templates)
      expect(dispatcher.whole_app_keys_for('app/controllers/users_controller.rb')).to include(:view_templates)
    end

    it 'matches migrations only at the top level of db/migrate and db/*_migrate' do
      expect(keys_for('db/migrate/20240101000000_create_posts.rb')).to eq([:migrations])
      expect(keys_for('db/billing_migrate/20240101000000_create_invoices.rb')).to eq([:migrations])
      expect(keys_for('db/queue_migrate/20240101000000_create_jobs.rb')).to eq([:migrations])
      expect(keys_for('db/migrate/archive/20200101000000_old.rb')).to be_empty
      expect(keys_for('db/billing_migrate/archive/20200101000000_old.rb')).to be_empty
      expect(keys_for('db/_migrate/20200101000000_empty.rb')).to be_empty
    end

    it 'routes erb templates to the view template and caching extractors' do
      expect(keys_for('app/views/posts/index.html.erb')).to contain_exactly(:view_templates, :caching)
    end

    it 'routes haml templates to the view template and caching extractors' do
      expect(keys_for('app/views/widgets/show.html.haml')).to contain_exactly(:view_templates, :caching)
    end

    it 'routes jbuilder templates to the view template and caching extractors' do
      expect(keys_for('app/views/api/widgets/show.json.jbuilder')).to contain_exactly(:view_templates, :caching)
    end

    it 'routes spec and test files to test mappings by their suffix' do
      expect(keys_for('spec/models/post_spec.rb')).to eq([:test_mappings])
      expect(keys_for('test/models/post_test.rb')).to eq([:test_mappings])
      expect(keys_for('spec/support/helper.rb')).to be_empty
    end

    it 'returns nothing for a path no extractor claims' do
      expect(keys_for('NOTES.md')).to be_empty
      expect(keys_for('config/routes.rb')).to be_empty
    end

    it 'names a real extraction method on every rule' do
      described_class.file_rules.each do |rule|
        klass = Woods::Extractor::EXTRACTORS[rule.extractor_key]
        expect(klass).not_to(be_nil, "unknown extractor key #{rule.extractor_key}")
        expect(klass.instance_methods).to(
          include(rule.method_name),
          "#{klass} has no ##{rule.method_name}"
        )
      end
    end

    # A file-based extractor with no dispatch rule at all is a silently
    # un-indexable file type: new files of that kind would never enter the
    # index (#164 gap 1). Every FILE_BASED type must therefore be reachable
    # either per-file or through a wholesale re-run.
    it 'covers every file-based unit type' do
      expect(uncovered_extractor_keys).to be_empty
    end

    # Deriving the expectation from FILE_BASED alone left a hole exactly the
    # size of the bug it was meant to prevent: GRAPHQL_TYPES is its own
    # constant (four unit types sharing one extractor method), so it was never
    # in the expected set and `app/graphql` went unrouted — new types,
    # mutations and resolvers never entered the index, which is #164 gap 1
    # verbatim.
    #
    # The honest invariant is a subtraction, not a list: every unit type Woods
    # knows about must be reachable *somehow* — per file, wholesale, or by
    # runtime class discovery. Anything left over is un-indexable.
    # `rails_source` used to sit outside app-change dispatch entirely (only
    # `woods:extract_framework` wrote it, bypassing the pipeline); since #169
    # it is a Gemfile.lock-triggered whole-app extractor, so the exemption
    # list is empty and every unit type has a route.
    it 'leaves no unit type reachable by no route at all' do
      class_based = Woods::Extractor::CLASS_BASED_DISCOVERY.values.map { |spec| spec[:type] }
      unreachable = Woods::Extractor::TYPE_TO_EXTRACTOR_KEY.except(*class_based)
                                                           .values.to_set - covered_extractor_keys

      expect(unreachable).to(be_empty, "unit types with no dispatch route: #{unreachable.to_a.inspect}")
    end

    def covered_extractor_keys
      described_class.file_rules.to_set(&:extractor_key) +
        described_class.whole_app_rules.to_set(&:extractor_key)
    end

    def uncovered_extractor_keys
      expected = Woods::Extractor::FILE_BASED.keys.to_set do |type|
        Woods::Extractor::TYPE_TO_EXTRACTOR_KEY[type]
      end
      expected - covered_extractor_keys
    end

    # Confirmed against a booted app during review: without this rule a created
    # type/mutation/resolver produced no unit and a rename lost the unit
    # outright (old side pruned, new side ignored). GraphQL types are not class
    # -discoverable either, so dispatch is the only route they have.
    it 'routes every graphql file kind to the graphql extractor' do
      %w[
        app/graphql/types/user_type.rb
        app/graphql/mutations/create_user.rb
        app/graphql/resolvers/user_resolver.rb
        app/graphql/nested/deeply/thing_type.rb
      ].each do |path|
        expect(keys_for(path)).to(include(:graphql), "#{path} did not route to the graphql extractor")
        expect(dispatcher.relevant?(path)).to(be(true), "#{path} would be filtered out before dispatch")
      end
    end

    it 'names extract_graphql_file as the method for the graphql rule' do
      rule = described_class.file_rules.find { |r| r.extractor_key == :graphql }

      expect(rule.method_name).to eq(:extract_graphql_file)
      expect(Woods::Extractors::GraphQLExtractor.instance_methods).to include(:extract_graphql_file)
    end

    # Scenic keeps only the highest _vNN of each view, so a per-file rule
    # would index a superseded version a full extraction drops.
    it 'routes database views wholesale rather than per file' do
      expect(keys_for('db/views/reports_v02.sql')).to be_empty
      expect(dispatcher.whole_app_keys_for('db/views/reports_v02.sql')).to include(:database_views)
    end
  end

  describe 'unclaimed Ruby (#672)' do
    around do |example|
      original = Woods.configuration
      Woods.configuration = Woods::Configuration.new
      example.run
    ensure
      Woods.configuration = original
    end

    it 'names the extractor whose file rule owns a path' do
      expect(described_class.claiming_key_for('app/services/checkout.rb')).to eq(:services)
      expect(described_class.claiming_key_for('app/models/concerns/auditable.rb')).to eq(:concerns)
    end

    it 'does not count the PORO, runtime-mixin, or caching scans as owning a path' do
      %w[app/helpers/date_helper.rb app/models/value_object.rb app/controllers/posts_controller.rb].each do |path|
        expect(described_class.claiming_key_for(path)).to(be_nil, path)
      end
    end

    it 'sweeps Ruby under app/ that no file rule owns' do
      %w[
        app/helpers/date_helper.rb app/view_models/billing_view.rb app/constraints/non_production_constraint.rb
        app/lib/slugifier.rb app/views/components/builders/tailwind.rb app/controllers/posts_controller.rb
      ].each { |path| expect(described_class.unclaimed?(path)).to(be(true), path) }
    end

    it 'never sweeps owned paths, assets, javascript, or non-Ruby files' do
      %w[
        app/services/checkout.rb app/models/concerns/auditable.rb app/assets/config/manifest.rb
        app/javascript/setup.rb app/helpers/date_helper.js lib/slugifier.rb
      ].each { |path| expect(described_class.unclaimed?(path)).to(be(false), path) }
    end

    it 'follows the configured globs' do
      Woods.configuration.unclaimed_ruby_paths = ['app/helpers/**/*.rb']

      expect(described_class.unclaimed?('app/helpers/date_helper.rb')).to be(true)
      expect(described_class.unclaimed?('app/view_models/billing_view.rb')).to be(false)
    end

    it 'serializes rules without process-specific values, so capture fingerprints survive a restart' do
      require 'woods/source_inputs/scopes'
      rules = -> { JSON.generate(described_class.file_rules.map(&:to_h)) }
      fingerprint = -> { Woods::SourceInputs::Scopes.new(extra_roots: []).fingerprint }
      before_rules = rules.call
      before_fingerprint = fingerprint.call

      described_class.reset!

      expect(rules.call).to eq(before_rules)
      expect(fingerprint.call).to eq(before_fingerprint)
    end

    it 'lists every owning extractor of a path' do
      expect(described_class.claiming_keys_for('app/policies/post_policy.rb')).to contain_exactly(:policies,
                                                                                                  :pundit_policies)
      expect(described_class.claiming_keys_for('app/helpers/date_helper.rb')).to eq([])
    end

    it 'offers owned Ruby under the globs as a fallback candidate, and nothing else' do
      expect(described_class.fallback_candidate?('app/serializers/serializer_helpers.rb')).to be(true)
      expect(described_class.fallback_candidate?('app/graphql/loaders/association_loader.rb')).to be(true)
      %w[app/helpers/date_helper.rb app/assets/config/x.rb lib/reporting/csv.rb app/views/posts/index.html.erb]
        .each { |path| expect(described_class.fallback_candidate?(path)).to(be(false), path) }
    end

    it 'routes swept paths and app/models to the PORO extractor, whatever the globs say' do
      Woods.configuration.unclaimed_ruby_paths = []

      expect(keys_for('app/models/value_object.rb')).to include(:poros)
      expect(keys_for('app/helpers/date_helper.rb')).not_to include(:poros)

      Woods.configuration.unclaimed_ruby_paths = ['app/**/*.rb']

      expect(keys_for('app/helpers/date_helper.rb')).to include(:poros)
      expect(keys_for('app/services/checkout.rb')).not_to include(:poros)
      expect(keys_for('app/models/concerns/auditable.rb')).not_to include(:poros)
    end
  end

  describe '#whole_app_keys_for' do
    it 'triggers a routes re-run on config/routes.rb' do
      expect(dispatcher.whole_app_keys_for('config/routes.rb')).to include(:routes)
    end

    it 'triggers a routes re-run on a drawn route file' do
      expect(dispatcher.whole_app_keys_for('config/routes/admin.rb')).to include(:routes)
    end

    it 'triggers a middleware re-run on an initializer' do
      expect(dispatcher.whole_app_keys_for('config/initializers/rack.rb')).to include(:middleware)
    end

    it 'triggers a scheduled-job re-run on each known schedule file' do
      Woods::Extractors::ScheduledJobExtractor::SCHEDULE_FILES.each_key do |path|
        expect(dispatcher.whole_app_keys_for(path)).to include(:scheduled_jobs)
      end
    end

    it 'triggers a scheduled-job re-run on a Ruby source that can register periodic jobs' do
      %w[config/initializers/sidekiq.rb config/initializers/jobs/periodic.rb
         config/environments/production.rb config/application.rb].each do |path|
        expect(dispatcher.whole_app_keys_for(path)).to include(:scheduled_jobs)
      end
      expect(dispatcher.whole_app_keys_for('config/initializers/inflections.yml')).not_to include(:scheduled_jobs)
    end

    it 'triggers a scheduled-job re-run on a job file, whose presence decides job_class_resolved' do
      %w[app/jobs/nightly_report_job.rb app/workers/sweep_worker.rb app/sidekiq/ledger/purge_worker.rb].each do |path|
        expect(dispatcher.whole_app_keys_for(path)).to include(:scheduled_jobs), path
      end
      expect(dispatcher.whole_app_keys_for('app/jobs/README.md')).not_to include(:scheduled_jobs)
    end

    it 'triggers state-machine and event re-runs on a model change' do
      expect(dispatcher.whole_app_keys_for('app/models/post.rb')).to include(:state_machines, :events)
    end

    it 'triggers a state-machine re-run on a schema change, whose columns decide callback writes (#796)' do
      %w[db/schema.rb db/structure.sql db/migrate/20260101000000_add_published_at.rb
         db/billing_migrate/20260101000000_add_status.rb].each do |path|
        expect(dispatcher.whole_app_keys_for(path)).to include(:state_machines), path
      end
      expect(dispatcher.whole_app_keys_for('db/seeds.rb')).not_to include(:state_machines)
    end

    describe 'the events rule' do
      def event_rule
        described_class.whole_app_rules.find { |rule| rule.extractor_key == :events }
      end

      before { Woods.configuration = Woods::Configuration.new }

      it 'scans app/ only by default' do
        expect(dispatcher.whole_app_keys_for('app/services/ledger.rb')).to include(:events)
        expect(dispatcher.whole_app_keys_for('lib/ledger/bus.rb')).not_to include(:events)
      end

      it 'follows configured event_paths without an explicit reset' do
        described_class.whole_app_rules
        Woods.configuration.event_paths = %w[app lib]

        expect(dispatcher.whole_app_keys_for('lib/ledger/bus.rb')).to include(:events)
        expect(dispatcher.whole_app_keys_for('lib/ledger/bus.rake')).not_to include(:events)
      end

      it 'matches a root spelled ./lib or lib//ledger the same way the full run scans it' do
        Woods.configuration.event_paths = ['./lib', 'vendor//ledger']

        expect(dispatcher.whole_app_keys_for('lib/ledger/bus.rb')).to include(:events)
        expect(dispatcher.whole_app_keys_for('vendor/ledger/bus.rb')).to include(:events)
      end

      it 'treats . as every Ruby file under the root' do
        Woods.configuration.event_paths = ['.']

        expect(dispatcher.whole_app_keys_for('lib/ledger/bus.rb')).to include(:events)
        expect(dispatcher.whole_app_keys_for('bus.rb')).to include(:events)
        expect(dispatcher.whole_app_keys_for('lib/ledger/bus.rake')).not_to include(:events)
      end

      it 'returns to the default when the configuration object is replaced' do
        Woods.configuration.event_paths = %w[app lib]
        described_class.whole_app_rules
        Woods.configuration = Woods::Configuration.new

        expect(dispatcher.whole_app_keys_for('lib/ledger/bus.rb')).not_to include(:events)
      end

      it 'keeps the other whole-app rules memoized while event_paths is unchanged' do
        expect(described_class.whole_app_rules).to be(described_class.whole_app_rules)
      end

      it 'serializes as plain data naming the configured roots' do
        Woods.configuration.event_paths = %w[app lib]

        expect(JSON.parse(JSON.generate(event_rule.to_h))).to include('dirs' => %w[app lib], 'extensions' => ['.rb'])
        expect(event_rule.to_h.values.flatten).to all(be_a(String).or(be_a(Symbol)).or(be_nil).or(be(false)))
      end
    end

    context 'with rake task paths' do
      before { Woods.configuration = Woods::Configuration.new }

      def rake_rules
        described_class.whole_app_rules.select { |rule| rule.extractor_key == :rake_tasks }
      end

      it 'triggers a rake_tasks re-run for every default root and its support Ruby' do
        %w[lib/tasks/export.rake lib/tasks/support/format.rb rake/deploy.rake rake/lib/container.rb
           Rakefile].each do |path|
          expect(dispatcher.whole_app_keys_for(path)).to include(:rake_tasks), path
        end
      end

      it 'leaves other paths alone' do
        %w[lib/export.rake rake/notes.md engines/billing/Rakefile app/models/widget.rb].each do |path|
          expect(dispatcher.whole_app_keys_for(path)).not_to include(:rake_tasks), path
        end
      end

      it 're-runs test_mappings on a root rake file, whose task names task specs resolve against' do
        expect(dispatcher.whole_app_keys_for('rake/deploy.rake')).to include(:rake_tasks, :test_mappings)
        expect(dispatcher.whole_app_keys_for('Rakefile')).to include(:rake_tasks, :test_mappings)
      end

      it 'makes the new roots relevant to an incremental run' do
        expect(dispatcher).to be_relevant('rake/deploy.rake')
        expect(dispatcher).to be_relevant('rake/lib/container.rb')
      end

      it 'follows configured rake_task_paths without an explicit reset' do
        described_class.whole_app_rules
        Woods.configuration.rake_task_paths = ['ops/*.rake']

        expect(dispatcher.whole_app_keys_for('ops/deploy.rake')).to include(:rake_tasks)
        expect(dispatcher.whole_app_keys_for('ops/nested/deploy.rake')).not_to include(:rake_tasks)
        expect(dispatcher.whole_app_keys_for('ops/nested/helper.rb')).to include(:rake_tasks)
        expect(dispatcher.whole_app_keys_for('lib/tasks/export.rake')).not_to include(:rake_tasks)
      end

      it 'serializes as plain data naming the configured roots' do
        serialized = JSON.parse(JSON.generate(rake_rules.map(&:to_h)))

        expect(serialized.map { |rule| rule.values_at('dirs', 'extensions', 'exact_paths') }).to eq(
          [[['lib/tasks'], %w[.rake .rb], nil], [['rake'], %w[.rake .rb], nil], [[], nil, ['Rakefile']]]
        )
        expect(rake_rules.map(&:matcher)).to all(be_nil)
      end
    end

    describe 'the js_modules rule' do
      def js_rule
        described_class.whole_app_rules.find { |rule| rule.extractor_key == :js_modules }
      end

      it 'describes each glob with its own directory and extensions' do
        shapes = described_class.whole_app_rules.select { |rule| rule.extractor_key == :js_modules }
                                .map { |rule| [rule.dirs, rule.extensions] }

        expect(shapes).to eq([[%w[app/assets/javascripts], %w[.js]], [%w[app/javascript], %w[.js .ts .jsx .tsx .mjs]]])
      end

      before { Woods.configuration = Woods::Configuration.new }

      it 'triggers a js_modules re-run on a module under the default roots' do
        %w[app/javascript/controllers/clipboard_controller.js app/javascript/widgets/picker.tsx
           app/assets/javascripts/legacy.js].each do |path|
          expect(dispatcher.whole_app_keys_for(path)).to eq([:js_modules]), path
          expect(dispatcher).to be_relevant(path)
        end
      end

      it 'does not trigger on vendored, generated, minified or non-module files' do
        %w[app/javascript/vendor/chart.js app/assets/javascripts/builds/application.js
           app/javascript/widgets/picker.min.js app/javascript/types.d.ts app/javascript/site.css
           node_modules/pkg/index.js].each do |path|
          expect(dispatcher.whole_app_keys_for(path)).not_to include(:js_modules), path
        end
      end

      it 'follows configured javascript_paths without an explicit reset' do
        described_class.whole_app_rules
        Woods.configuration.javascript_paths = ['frontend/**/*.ts']

        expect(dispatcher.whole_app_keys_for('frontend/widgets/picker.ts')).to include(:js_modules)
        expect(dispatcher.whole_app_keys_for('app/javascript/entry.js')).not_to include(:js_modules)
      end

      it 'serializes as plain data naming the configured roots, with a named matcher and no Proc' do
        Woods.configuration.javascript_paths = ['frontend/**/*.ts']

        expect(JSON.parse(JSON.generate(js_rule.to_h)))
          .to include('dirs' => ['frontend'], 'matcher' => 'js_module_path?',
                      'extensions' => %w[.ts])
        expect(js_rule.to_h.values.flatten).to all(be_a(String).or(be_a(Symbol)).or(be_nil).or(be(false)))
      end
    end

    it 'triggers a factory re-run on a factory file' do
      expect(dispatcher.whole_app_keys_for('spec/factories/posts.rb')).to include(:factories)
    end

    # Framework/gem sources are a function of the installed dependency set, so
    # the lockfile is their one honest trigger (#169). The
    # `include_framework_sources` gate lives in the extractor, not in the
    # rule — dispatch stays configuration-blind.
    it 'triggers a rails_source re-run on Gemfile.lock, alongside engines and middleware' do
      expect(dispatcher.whole_app_keys_for('Gemfile.lock'))
        .to include(:rails_source, :engines, :middleware)
    end

    it 'does not trigger rails_source for app files or the Gemfile itself' do
      expect(dispatcher.whole_app_keys_for('Gemfile')).not_to include(:rails_source)
      expect(dispatcher.whole_app_keys_for('app/models/post.rb')).not_to include(:rails_source)
    end

    # Test support is referenced by name from other files, so both the
    # support units and the test mappings that resolve those names re-run
    # wholesale when a support file changes.
    it 'triggers test_support and test_mappings re-runs on a test support file' do
      %w[spec/support/analytics_helpers.rb spec/support/shared/pages.rb spec/rails_helper.rb
         spec/lib/ledger_fixtures.rb test/support/sign_in.rb test/test_helper.rb].each do |path|
        expect(dispatcher.whole_app_keys_for(path)).to include(:test_support, :test_mappings), path
      end
    end

    it 'follows config.test_support_paths' do
      original = Woods.configuration.test_support_paths
      Woods.configuration.test_support_paths = ['features/support/**/*.rb']

      expect(dispatcher.whole_app_keys_for('features/support/env.rb')).to include(:test_support, :test_mappings)
      expect(dispatcher.whole_app_keys_for('spec/support/analytics_helpers.rb')).not_to include(:test_support)
      expect(dispatcher).to be_relevant('features/support/env.rb')
    ensure
      Woods.configuration.test_support_paths = original
    end

    it 're-runs test_support, not test_mappings, on a factory file' do
      keys = dispatcher.whole_app_keys_for('spec/factories/widgets.rb')

      expect(keys).to include(:factories, :test_support)
      expect(keys).not_to include(:test_mappings)
    end

    it 're-runs test_mappings on a rake file, whose task names task specs resolve against' do
      expect(dispatcher.whole_app_keys_for('lib/tasks/ledger.rake')).to include(:rake_tasks, :test_mappings)
    end

    it 'treats a _test.rb fixture under spec/ as test support, since only test/ holds Minitest tests' do
      expect(dispatcher.whole_app_keys_for('spec/lib/translators/spec_test.rb')).to include(:test_support)
      expect(dispatcher.file_rules_for('spec/lib/translators/spec_test.rb')).to be_empty
      expect(dispatcher.whole_app_keys_for('test/lib/ledger_test.rb')).not_to include(:test_support)
    end

    it 'dispatches a changed test file per file, with no wholesale re-run' do
      %w[spec/models/widget_spec.rb spec/support/widget_helper_spec.rb test/models/widget_test.rb].each do |path|
        expect(dispatcher.whole_app_keys_for(path)).to be_empty, path
        expect(dispatcher.file_rules_for(path).map(&:extractor_key)).to eq([:test_mappings]), path
      end
    end

    it 'serializes the whole-app rules without process-specific values' do
      rules = -> { JSON.generate(described_class.whole_app_rules.map(&:to_h)) }
      before_rules = rules.call

      described_class.reset!

      expect(rules.call).to eq(before_rules)
      expect(before_rules).not_to include('Proc', 'lambda')
    end

    it 'triggers nothing for an unrelated path' do
      expect(dispatcher.whole_app_keys_for('README.md')).to be_empty
    end

    it 'unions the triggers across a whole change set' do
      keys = dispatcher.whole_app_keys_for_all(['config/routes.rb', 'app/models/post.rb'])

      expect(keys).to include(:routes, :state_machines, :events)
    end

    it 'names a unit type for every whole-app rule' do
      described_class.whole_app_rules.each do |rule|
        expect(Woods::Extractor::WHOLE_APP_EXTRACTORS).to have_key(rule.extractor_key)
      end
    end
  end

  # The `woods:incremental` rake task filters a raw git diff through this
  # before handing it to extract_changed. A path dropped here never reaches
  # the index however good the dispatch behind it is.
  describe '#relevant?' do
    it 'accepts paths a file rule claims' do
      expect(dispatcher).to be_relevant('app/services/checkout.rb')
      expect(dispatcher).to be_relevant('config/locales/en.yml')
      expect(dispatcher).to be_relevant('lib/tasks/export.rake')
      expect(dispatcher).to be_relevant('spec/models/post_spec.rb')
    end

    it 'accepts paths that only trigger a whole-app re-run' do
      expect(dispatcher).to be_relevant('config/routes.rb')
      expect(dispatcher).to be_relevant('Gemfile.lock')
      expect(dispatcher).to be_relevant('db/views/reports_v01.sql')
      expect(dispatcher).to be_relevant('spec/factories/posts.rb')
    end

    it 'accepts any Ruby file under app/, since class-based types are found by descendants' do
      expect(dispatcher).to be_relevant('app/channels/chat_channel.rb')
      expect(dispatcher).to be_relevant('app/mailers/user_mailer.rb')
    end

    it 'rejects paths no extractor cares about' do
      expect(dispatcher).not_to be_relevant('NOTES.md')
      expect(dispatcher).not_to be_relevant('app/assets/stylesheets/application.css')
      expect(dispatcher).not_to be_relevant('.github/workflows/ci.yml')
    end
  end

  describe '#whole_app_keys_for packages (#280)' do
    it 'fires the packages re-run for any package.yml or packwerk.yml' do
      expect(dispatcher.whole_app_keys_for('package.yml')).to include(:packages)
      expect(dispatcher.whole_app_keys_for('packs/billing/package.yml')).to include(:packages)
      expect(dispatcher.whole_app_keys_for('packwerk.yml')).to include(:packages)
    end

    it 'ignores package.yml under vendored or generated trees' do
      expect(dispatcher.whole_app_keys_for('node_modules/x/package.yml')).not_to include(:packages)
      expect(dispatcher.whole_app_keys_for('vendor/bundle/gems/x/package.yml')).not_to include(:packages)
    end

    it 'treats a package.yml as relevant to incremental extraction' do
      expect(dispatcher.relevant?('packs/billing/package.yml')).to be(true)
      expect(dispatcher.file_rules_for('packs/billing/package.yml')).to be_empty
    end
  end

  describe '#whole_app_keys_for GraphQL operation documents' do
    it 're-runs the operation family for a document under a configured root' do
      expect(dispatcher.whole_app_keys_for('app/javascript/widgets/widget_list.graphql')).to eq([:graphql_operations])
      expect(dispatcher.whole_app_keys_for('app/frontend/widgets/create_widget.gql')).to eq([:graphql_operations])
      expect(dispatcher.relevant?('app/javascript/widgets/widget_list.graphql')).to be(true)
    end

    it 're-runs the operation family when the server schema changes' do
      expect(dispatcher.whole_app_keys_for('app/graphql/types/widget_type.rb')).to include(:graphql_operations)
    end

    it 'ignores other client files, documents outside the roots and installed packages' do
      %w[app/javascript/widgets/widget_list.ts docs/widget_list.graphql
         app/javascript/node_modules/pkg/widget_list.graphql app/graphql/schema.graphql].each do |path|
        expect(dispatcher.whole_app_keys_for(path)).not_to include(:graphql_operations), path
      end
    end

    it 'ignores a root-level node_modules whatever the configured globs' do
      original = Woods.configuration
      Woods.configuration = Woods::Configuration.new
      Woods.configuration.graphql_document_paths = ['**/*.graphql']

      expect(dispatcher.whole_app_keys_for('node_modules/pkg/widget_list.graphql')).to eq([])
      expect(Woods::GraphQLDocumentPaths.match?('node_modules/pkg/widget_list.graphql')).to be(false)
      expect(dispatcher.whole_app_keys_for('client/widgets/widget_list.graphql')).to eq([:graphql_operations])
    ensure
      Woods.configuration = original
    end

    it 'follows config.graphql_document_paths' do
      original = Woods.configuration
      Woods.configuration = Woods::Configuration.new
      Woods.configuration.graphql_document_paths = ['client/**/*.graphql']

      expect(dispatcher.whole_app_keys_for('client/widgets/widget_list.graphql')).to eq([:graphql_operations])
      expect(dispatcher.whole_app_keys_for('app/javascript/widgets/widget_list.graphql')).to eq([])
    ensure
      Woods.configuration = original
    end

    it 'serializes its rules without a Proc' do
      rules = described_class.whole_app_rules.select { |rule| rule.extractor_key == :graphql_operations }

      expect(rules.size).to eq(2)
      expect(rules.flat_map { |rule| rule.to_h.values }.grep(Proc)).to eq([])
      expect(JSON.generate(rules.map(&:to_h))).to include('graphql_document_path?')
    end
  end
end
