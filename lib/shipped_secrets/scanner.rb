# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'find'
require 'json'
require 'open3'
require 'set'
require 'tmpdir'
require_relative 'binary_inputs'
require_relative 'trufflehog'
require_relative 'standalone'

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

  # Returns the findings in the part of an .xcarchive.zip or .ipa that ships: Products/ or Payload/.
  def scan_archive(archive_zip, trufflehog:)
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

      scan_tree(archive_root(extracted, archive_zip), work, trufflehog: trufflehog)
    end
  end

  def archive_root(extracted, archive_zip)
    directory = File.realpath(extracted)
    roots = Dir.glob(['*.xcarchive/Products', 'Payload'], base: directory)
    raise ArgumentError, "Expected one *.xcarchive/Products or Payload in #{archive_zip}, found #{roots.size}" unless roots.one?

    root = File.realpath(File.join(directory, roots.first))
    raise ArgumentError, "Expected a shipped directory inside #{archive_zip}" unless root.start_with?("#{directory}/") && File.directory?(root)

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
    values = Set.new
    opaque = Set.new
    collect = lambda do |path, value|
      value.each_line(chomp: true) do |line|
        detector = standalone_detector(line)
        values << [detector, line, path] if detector
      end
    end
    sources = prepare_dumps(root, dumps_dir, opaque: opaque, &collect)

    exclude = File.join(work, 'exclude-binaries.txt')
    binaries = sources.values.uniq.reject { |path| xml_plist?(path) }
    File.write(exclude, binaries.map { |path| "^#{Regexp.escape(path)}$" }.join("\n"))

    results = run_trufflehog(trufflehog, root, dumps_dir, exclude: exclude, sources: sources)
    results.each do |result|
      file = result.dig('SourceMetadata', 'Data', 'Filesystem', 'file')
      origin = sources.fetch(file, file)
      detector = detector_name(result)
      if detector == 'DecodedShippedStrings'
        if (block = decoded_block(result, opaque.include?(file)))
          collect.call(origin, block)
        end
      else
        values << [detector, secret(result), origin]
      end
    end
    consolidate_findings(values, root)
  end

  # Only TruffleHog can see the contents it unpacked or decoded. Its UTF-16
  # decoder joins scattered bytes (trufflesecurity/trufflehog#5611).
  def decoded_block(result, opaque)
    case result['DecoderName']
    when 'UTF16' then return
    when 'PLAIN'
      return unless opaque

      block = secret(result)
      # A leading LF proves a line boundary. A later archive chunk can otherwise
      # start halfway through a value. Its overlap already covers the full line.
      line = result.dig('SourceMetadata', 'Data', 'Filesystem', 'line')
      return block.partition("\n").last if line.to_i > 1 && !block.start_with?("\n")
    end
    secret(result)
  end

  def consolidate_findings(values, root)
    # TruffleHog's URI digest can omit a query or part of the path. Keep its
    # existing approvals for the same HTTP credential in the same shipped file.
    uri_credentials = values.filter_map { |name, value, path| [path, http_credential(value)] if name == 'URI' }.to_set
    values.filter_map do |name, value, path|
      next if name == 'URLWithCredentials' && uri_credentials.include?([path, http_credential(value)])
      next if name == 'ZendeskShapedToken' && values.include?(['BareHexKey', value, path])

      Finding.new(detector: name, digest: digest(value), path: path.delete_prefix("#{root}/"))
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
