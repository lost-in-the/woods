# frozen_string_literal: true

require_relative 'extractors/source_origin'
require_relative 'watch/tree_scan'

module Woods
  # Discovers Rails autoloaded directories outside the standard `app/` and
  # `lib/` roots (for example `packs/*/app/*` in Packwerk apps). Never boots
  # Rails: returns `[]` when Rails is not loaded or defines no extra autoload
  # roots inside the application root.
  module AutoloadedRoots
    STANDARD_ROOTS = %w[app lib].freeze
    REJECTED_SEGMENTS = ['', '.', '..', 'vendor', 'node_modules'].freeze
    CONFIG_PATH_KEYS = %i[autoload_paths eager_load_paths autoload_once_paths].freeze
    private_constant :STANDARD_ROOTS, :REJECTED_SEGMENTS, :CONFIG_PATH_KEYS

    module_function

    # @param root [String, Pathname, nil] application root (defaults to Rails.root)
    # @return [Array<String>] collapsed, sorted root-relative directories
    def call(root: nil)
      app_root = resolve_app_root(root)
      return [] unless app_root

      expanded = File.expand_path(app_root)
      prefixes = root_prefixes(expanded)
      gem_roots = gem_install_prefixes(prefixes)
      collapse(raw_dirs.flat_map { |dir| normalize_dir(dir, expanded, prefixes, gem_roots) })
    rescue StandardError => e
      log_warning('Autoloaded root discovery failed', e)
      []
    end

    # Drop duplicate and nested roots so a parent root covers child roots beneath it.
    #
    # @param roots [Array<String>] root-relative directories
    # @return [Array<String>] sorted, minimal root set
    def collapse(roots)
      cleaned = Array(roots).map { |root| root.to_s.delete_suffix('/') }.reject(&:empty?).uniq
      cleaned.sort_by { |root| [root.length, root] }.each_with_object([]) do |root, kept|
        kept << root unless kept.any? { |parent| root.start_with?("#{parent}/") }
      end.sort
    end

    def resolve_app_root(root)
      text = (root || (Rails.root if defined?(Rails) && Rails.respond_to?(:root))).to_s
      text.empty? ? nil : text
    end

    def root_prefixes(expanded)
      [expanded, real_directory(expanded)].compact.uniq.map { |dir| "#{dir.delete_suffix('/')}#{File::SEPARATOR}" }
    end

    def raw_dirs
      return [] unless defined?(Rails)

      zeitwerk_dirs + config_autoload_dirs
    end

    def zeitwerk_dirs
      active_autoloaders.flat_map { |loader| loader.respond_to?(:dirs) ? Array(loader.dirs).map(&:to_s) : [] }
    rescue StandardError => e
      log_warning('Zeitwerk autoloaded root lookup failed', e)
      []
    end

    def active_autoloaders
      return [] unless Rails.respond_to?(:autoloaders) && Rails.autoloaders

      autoloaders = Rails.autoloaders
      return autoloaders.to_a if autoloaders.respond_to?(:each)

      %i[main once].filter_map { |name| autoloaders.public_send(name) if autoloaders.respond_to?(name) }
    end

    def config_autoload_dirs
      app = Rails.application if Rails.respond_to?(:application)
      return [] unless app.respond_to?(:config)

      config = app.config
      CONFIG_PATH_KEYS.select { |key| config.respond_to?(key) }
                      .flat_map { |key| Array(config.public_send(key)).map(&:to_s) }
    rescue StandardError => e
      log_warning('Rails config autoloaded root lookup failed', e)
      []
    end

    def normalize_dir(dir, expanded_root, prefixes, gem_roots)
      absolute = existing_app_dir(dir, expanded_root, gem_roots)
      # The launcher already captures app/ and lib/ under their logical names.
      # Resolving those links first would add a new scope only after Rails boots.
      logical = strip_root_prefix(absolute, prefixes)
      return [] unless valid_relative?(logical)

      physical = real_directory(absolute)
      return [] unless physical && gem_roots.none? { |prefix| physical.start_with?(prefix) }

      relative = strip_root_prefix(physical, prefixes)
      # Watch events may use the loader's spelling or the resolved directory.
      return [] unless valid_relative?(relative, allow_standard: true)

      STANDARD_ROOTS.include?(relative.split('/').first) ? [logical] : [relative, logical]
    end

    def existing_app_dir(dir, expanded_root, gem_roots)
      text = dir.to_s
      return nil if text.empty? || text.include?("\0")

      absolute = File.expand_path(text, expanded_root)
      absolute if File.directory?(absolute) && gem_roots.none? { |gem_root| absolute.start_with?(gem_root) }
    end

    def strip_root_prefix(path, prefixes)
      prefixes.find { |base| path&.start_with?(base) }&.then { |prefix| path.delete_prefix(prefix).delete_suffix('/') }
    end

    def valid_relative?(relative, allow_standard: false)
      parts = relative.to_s.split('/', -1)
      return false if parts.empty? || (parts & REJECTED_SEGMENTS).any?

      (allow_standard || !STANDARD_ROOTS.include?(parts.first)) &&
        !Watch::TreeScan.skip?(relative, Watch::TreeScan::DEFAULT_IGNORED_DIRECTORIES)
    end

    def real_directory(path)
      File.realpath(path)
    rescue SystemCallError
      nil
    end

    def gem_install_prefixes(app_prefixes)
      Extractors::SourceOrigin.gem_install_roots.select do |prefix|
        app_prefixes.any? { |app_prefix| prefix.start_with?(app_prefix) && prefix != app_prefix }
      end
    end

    def log_warning(context, error)
      logger = Rails.logger if defined?(Rails) && Rails.respond_to?(:logger)
      logger&.warn("[Woods] #{context}: #{error.class}: #{error.message}")
    rescue StandardError
      nil
    end

    private_class_method :resolve_app_root, :root_prefixes, :raw_dirs, :zeitwerk_dirs, :active_autoloaders,
                         :config_autoload_dirs, :normalize_dir, :existing_app_dir,
                         :strip_root_prefix, :valid_relative?, :real_directory,
                         :gem_install_prefixes, :log_warning
  end
end
