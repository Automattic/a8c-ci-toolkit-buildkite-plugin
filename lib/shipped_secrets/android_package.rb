# frozen_string_literal: true

require_relative 'android_package/archive'
require_relative 'android_package/dex'
require_relative 'android_package/resources'

# Select Android SDK Build Tools and scan the shipping contents of APKs and bundles.
module ShippedSecrets
  def self.find_aapt2
    sdk = %w[ANDROID_HOME ANDROID_SDK_ROOT].filter_map { |key| ENV.fetch(key, nil) }.find { |path| !path.empty? }
    (sdk && sdk_aapt2(sdk)) || path_aapt2
  end

  def self.sdk_aapt2(sdk)
    base = File.join(sdk, 'build-tools')
    versions = Dir.glob('*/aapt2', base: base).filter_map do |tool|
      version = File.dirname(tool)
      version if version.match?(/\A\d+(?:\.\d+)*\z/) && File.executable?(File.join(base, tool))
    end
    latest = versions.max_by { |version| version.split('.').map(&:to_i) }
    File.join(base, latest, 'aapt2') if latest
  end

  def self.path_aapt2
    ENV.fetch('PATH').split(File::PATH_SEPARATOR).each do |dir|
      tool = File.join(dir, 'aapt2')
      return tool if File.file?(tool) && File.executable?(tool)
    end
    nil
  end

  def self.scan_android(path, work, trufflehog:)
    yield(File.extname(path).casecmp?('.aab') ? 'Bundle modules' : 'APK contents') if block_given?
    root = File.join(work, 'archive')
    Dir.mkdir(root)
    scan_tree(root, work, trufflehog: trufflehog, android: AndroidPackage.new(path, root))
  rescue AndroidPackage::Error => e
    raise "Could not scan #{path.inspect}: #{e.message}"
  end

  # Prepares APK entries and the shipped modules of an Android App Bundle for the filesystem scan.
  class AndroidPackage
    class Error < StandardError; end

    Entry = Data.define(:path, :relative, :manifest, :target, :size, :crc)

    def initialize(path, root)
      @path = File.absolute_path(path)
      @root = root
      @scratch = File.join(File.dirname(root), 'resources')
      @bundle = File.extname(path).downcase == '.aab'
      @compiled_xml = Set.new
    end

    def prepare(&)
      Dir.mkdir(@scratch)
      archive = Archive.new(@path, @scratch)
      entries = shipped_entries(archive.members)
      @resources = Resources.new(@scratch, &)
      table_name = @bundle ? 'resources.pb' : 'resources.arsc'
      tables, others = entries.partition { |entry| entry.relative == table_name }
      archive.extract(entries, bundle: @bundle, include_tables: tables.any?)

      paths = entries.to_h { |entry| [entry.path, entry.target] }
      prepare_tables(tables, paths)
      prepare_entries(others)
      paths.invert
    rescue Error
      raise
    rescue StandardError
      # Parser and system exceptions can include the data being scanned.
      raise Error, 'Could not prepare Android package'
    end

    private

    def shipped_entries(files)
      required = @bundle ? %w[BundleConfig.pb base/manifest/AndroidManifest.xml] : %w[AndroidManifest.xml]
      raise Error, 'Missing Android package manifest or bundle configuration' unless required.all? { |name| files.key?(name) }

      files.each_with_index.filter_map do |(path, (size, crc)), index|
        relative, manifest = module_paths(path, files)
        next unless relative

        # Separate basenames so case-sensitive Android files stay distinct on macOS.
        directory = File.join(@root, index.to_s)
        Dir.mkdir(directory)
        target = File.join(directory, File.basename(path))
        Entry.new(path: path, relative: relative, manifest: manifest, target: target, size: size, crc: crc)
      end
    end

    def module_paths(path, files)
      return [validate_path(path), 'AndroidManifest.xml'] unless @bundle

      mod, relative = path.split('/', 2)
      return if relative.nil? || %w[BUNDLE-METADATA META-INF].include?(mod)

      validate_path(path)

      manifest = "#{mod}/manifest/AndroidManifest.xml"
      raise Error, 'Missing Android module manifest' unless files.key?(manifest)

      [relative, manifest] if relative == 'resources.pb' || relative.include?('/')
    end

    def validate_path(path)
      raise Error, 'Invalid Android package entry path' if path.include?('\\') || path.split('/', -1).intersect?(['', '.', '..'])

      path
    end

    # Resource tables identify compiled XML files even when AAPT2 shortened their paths.
    def prepare_tables(tables, paths)
      tables.each do |entry|
        @resources.dump_table(entry, paths.fetch(entry.manifest))
        record_compiled_xml(entry.target, entry.path.delete_suffix(entry.relative))
      end
    end

    def compiled_xml?(entry, binary_xml)
      return true if entry.path == entry.manifest || binary_xml || @compiled_xml.include?(entry.path)

      @bundle && entry.relative.match?(%r{\Ares/(?!raw(?:-|/))[^/]+/.*\.xml\z})
    end

    def prepare_entries(entries)
      xml = []
      entries.each do |entry|
        header = File.binread(entry.target, 8).to_s
        # Android allows trailing bytes after the declared binary XML chunk.
        binary_xml = header.start_with?("\x03\0\x08\0") && header.unpack1('x4V').to_i.between?(8, entry.size)
        if compiled_xml?(entry, binary_xml)
          xml << [entry, @bundle && !binary_xml]
        elsif header.match?(Dex::MAGIC) || entry.relative.match?(%r{\A(?:dex/)?classes\d*\.dex\z})
          Dex.normalize(entry)
        end
      end
      @resources.dump_xml(xml)
    end

    def record_compiled_xml(target, prefix)
      File.foreach(target, mode: 'rb') do |line|
        match = /^\s*\(.*?\) \(file\) (.+?) type=(?:proto)?XML(?:\s|$)/n.match(line)
        next unless match

        path = match[1].force_encoding(Encoding::UTF_8)
        raise Error, 'Invalid compiled XML path' unless path.valid_encoding?

        @compiled_xml << "#{prefix}#{path}"
      end
    end
  end
end
