# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'find'
require 'open3'
require 'tmpdir'
require 'yaml'
require_relative 'android_package'
require_relative 'binary_inputs'
require_relative 'chunk_edges'
require_relative 'package'
require_relative 'trufflehog'

# Finds credentials in shipped app contents, reporting each by digest so its value never reaches the log.
module ShippedSecrets
  DETECTORS = File.join(__dir__, 'detectors.yml')
  DETECTOR_RULES = YAML.safe_load_file(File.join(__dir__, 'detector_rules.yml')).freeze

  Finding = Struct.new(:detector, :digest, :path, keyword_init: true) do
    def to_s
      "#{detector}  #{digest}  #{path}"
    end
  end

  module_function

  def digest(value)
    Digest::SHA256.hexdigest(value)[0, 16]
  end

  def validate_input(path)
    return if File.file?(path)

    raise ArgumentError, "Input does not exist or is unreadable: #{path}" unless File.directory?(path)
    raise ArgumentError, "Expected a .app directory: #{path}" unless File.extname(File.expand_path(path)) == '.app'
  end

  # Yields the selected directory relative to the archive and returns the findings in it.
  def scan_archive(archive_zip, trufflehog:, &on_root)
    Dir.mktmpdir('shipped-secrets') do |work|
      extracted = File.join(work, 'archive')
      Dir.mkdir(extracted)
      if %w[.apk .aab].include?(File.extname(archive_zip).downcase)
        on_root&.call(File.extname(archive_zip).casecmp?('.aab') ? 'Bundle modules' : 'APK contents')
        paths = AndroidPackage.new(archive_zip, extracted).prepare
        return scan_tree(extracted, work, trufflehog: trufflehog, android_paths: paths)
      end

      # Info-ZIP expands wildcards even in the archive operand. Give it a fixed, literal name.
      File.symlink(File.absolute_path(archive_zip), File.join(work, 'input.zip'))
      _, _, status = Open3.capture3('unzip', '-q', 'input.zip', '-d', 'archive', chdir: work)
      # Restored directory modes must permit traversal and cleanup of this private copy, even on failure.
      Find.find(extracted) do |path|
        stat = File.lstat(path)
        File.chmod(0o700, path) if stat.directory? && (stat.mode & 0o700) != 0o700
      end
      raise "unzip failed for #{archive_zip.inspect} (exit #{status.exitstatus})" unless status.success?

      root = archive_root(extracted, archive_zip, &on_root)
      scan_tree(root, work, trufflehog: trufflehog)
    end
  rescue AndroidPackage::Error => e
    raise "Could not scan #{archive_zip.inspect}: #{e.message}"
  end

  def archive_root(extracted, archive_zip)
    directory = File.realpath(extracted)
    roots = Dir.glob(['*.xcarchive/Products', 'Payload'], base: directory)
    raise ArgumentError, "Expected one *.xcarchive/Products or Payload in #{archive_zip}, found #{roots.size}" unless roots.one?

    root = File.realpath(File.join(directory, roots.first))
    raise ArgumentError, "Expected a shipped directory inside #{archive_zip}" unless root.start_with?("#{directory}/") && File.directory?(root)

    yield "#{roots.first}/" if block_given?
    root
  end

  # Returns the findings in a built .app, with paths starting at the bundle, e.g. `demo.app/demo.debug.dylib`.
  def scan_app(app, trufflehog:)
    name = File.basename(File.expand_path(app))
    root = File.realpath(app)
    Dir.mktmpdir('shipped-secrets') do |work|
      scan_tree(root, work, trufflehog: trufflehog).each do |finding|
        finding.path = File.join(name, finding.path)
      end
    end
  end

  # rubocop:disable-next Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
  def scan_tree(root, work, trufflehog:, android_paths: nil)
    paths = android_paths || shipped_files(root).to_h { |file| [file, file.delete_prefix("#{root}/").scrub] }
    dumps_dir = File.join(work, 'strings')
    FileUtils.mkdir_p(dumps_dir)
    values = Set.new
    opaque = Set.new
    collect = lambda do |path, value|
      each_standalone_value(value) { |detector, line| values << [detector, line, path] }
    end
    sources = prepare_dumps(root, dumps_dir, opaque: opaque, files: paths.keys, android: !android_paths.nil?) do |file, value|
      collect.call(paths.fetch(file), value)
    end

    exclude = File.join(work, 'exclude-binaries.txt')
    binaries = sources.values.uniq.reject { |path| xml_plist?(path) }
    File.write(exclude, binaries.map { |path| "^#{Regexp.escape(path)}$" }.join("\n"))

    # A generated dump and its source share the same shipped path in findings and diagnostics.
    sources.each { |dump, source| paths[dump] = paths.fetch(source) }
    paths.transform_keys! { |file| trufflehog_path(file) } unless android_paths
    results = run_trufflehog(trufflehog, root, dumps_dir, exclude: exclude, paths: paths)
    packaged = {}
    reject_cut_words(results, opaque: opaque).each do |result|
      file = result.dig('SourceMetadata', 'Data', 'Filesystem', 'file')
      origin = paths.fetch(file) { raise 'TruffleHog reported a finding outside the scan inputs' }
      detector = detector_name(result)
      value = secret(result)
      if detector != 'DecodedShippedStrings'
        values << [detector, value, origin]
      elsif result['DecoderName'] == 'PLAIN'
        # Physical text and generated dumps were checked directly. An engine
        # result for an opaque file can come from an unpacked member.
        next unless opaque.include?(file)

        each_standalone_value(value) { |_name, line| (packaged[file] ||= Set.new) << line }
      elsif result['DecoderName'] != 'UTF16'
        # The engine's UTF-16 decoder joins scattered bytes (trufflesecurity/trufflehog#5611).
        collect.call(origin, value)
      end
    end
    confirm_archive_lines(packaged) { |file, line| collect.call(paths.fetch(file), line) }
    consolidate_findings(values)
  end

  # rubocop:disable-next Metrics/CyclomaticComplexity
  def consolidate_findings(values)
    # TruffleHog's URI digest can omit a query or part of the path. Keep its
    # existing approvals for the same HTTP credential in the same shipped file.
    uri_credentials = values.filter_map { |name, value, path| [path, http_credential(value)] if name == 'URI' }.to_set
    values.filter_map do |name, value, path|
      next if name == 'URLWithCredentials' && uri_credentials.include?([path, http_credential(value)])

      preferred = DETECTOR_RULES.dig(name, 'prefer')
      next if preferred && values.include?([preferred, value, path])

      Finding.new(detector: name, digest: digest(value), path: path)
    end
  end

  # `Raw` holds only one part of a multi-part credential, such as an OAuth client ID without its secret.
  def secret(result)
    raw_v2 = result['RawV2']
    raw_v2.is_a?(String) && !raw_v2.empty? ? raw_v2 : result.fetch('Raw')
  end

  def detector_name(result)
    result['DetectorName'] == 'CustomRegex' ? result.dig('ExtraData', 'name') : result['DetectorName']
  end
end
