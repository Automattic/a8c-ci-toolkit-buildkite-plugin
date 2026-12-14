# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'find'
require 'json'
require 'open3'
require 'tmpdir'
require_relative 'binary_inputs'
require_relative 'trufflehog'

# Finds credentials in what an .xcarchive, an .ipa or a built .app ships, reporting each by digest so its value never reaches the log.
module ShippedSecrets
  DETECTORS = File.join(__dir__, 'detectors.yml')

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
      # Info-ZIP expands wildcards even in the archive operand. Give it a fixed, literal name.
      File.symlink(File.absolute_path(archive_zip), File.join(work, 'input.zip'))
      Dir.mkdir(extracted)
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

  def scan_tree(root, work, trufflehog:)
    dumps_dir = File.join(work, 'strings')
    FileUtils.mkdir_p(dumps_dir)
    sources = prepare_dumps(root, dumps_dir)

    exclude = File.join(work, 'exclude-binaries.txt')
    File.write(exclude, sources.values.uniq.map { |path| "^#{Regexp.escape(path)}$" }.join("\n"))

    results = run_trufflehog(trufflehog, root, dumps_dir, exclude: exclude, sources: sources)
    results.map do |result|
      file = result.dig('SourceMetadata', 'Data', 'Filesystem', 'file')
      origin = sources.fetch(file, file)
      Finding.new(
        detector: detector_name(result),
        digest: digest(secret(result)),
        path: origin.delete_prefix("#{root}/")
      )
    end.uniq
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
