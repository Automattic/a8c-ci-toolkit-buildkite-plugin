# frozen_string_literal: true

require 'json'
require 'open3'

# Run the pinned engine and translate its diagnostics without logging input contents.
module ShippedSecrets
  module_function

  # Linux unzip can write non-UTF-8 filenames. TruffleHog 3.99.7 reports each
  # run of invalid bytes as one ❗. NUL is a safe temporary marker in a path.
  def trufflehog_path(file)
    return file if file.valid_encoding?

    file.scrub("\0").gsub(/\0+/, '❗')
  end

  # Never apply a path approval if the engine cannot distinguish two filenames.
  def normalize_engine_paths(paths, opaque, work)
    aliases = {}
    paths.keys.each do |file|
      next if file.valid_encoding?

      name = trufflehog_path(file)
      raise 'Ambiguous filenames after TruffleHog path conversion' if paths.key?(name)

      paths[name] = paths.fetch(file)
      aliases[name] = file
      next unless opaque.delete?(file)

      # Archive confirmation passes filenames through JSON, so it needs a UTF-8 link.
      link = File.join(work, "archive-#{aliases.size}")
      File.symlink(file, link)
      paths[link] = paths.fetch(name)
      aliases[name] = link
      opaque.add(link)
    end
    aliases
  end

  # The chunk filter reopens plain files, so resolve reported names before it reads any bytes.
  def resolve_result_paths(results, paths, aliases)
    results.each do |result|
      source = result.dig('SourceMetadata', 'Data', 'Filesystem') || {}
      file = source['file']
      raise 'TruffleHog reported a finding outside the scan inputs' unless paths.key?(file)

      source['file'] = aliases.fetch(file, file)
    end
  end

  def run_trufflehog(trufflehog, root, dumps_dir, exclude:, paths:)
    command = [
      trufflehog, 'filesystem', root, dumps_dir,
      '--config', DETECTORS,
      '--exclude-paths', exclude,
      # TruffleHog otherwise keeps whichever decoder reports a match first.
      '--deduplication-cache-size=0',
      '--log-level=2', '--no-verification', '--no-ignore-tag', '--no-update', '--json', '--fail-on-scan-errors'
    ]
    stdout, stderr, status = Open3.capture3(*command)
    check_scan_status(stderr, status, paths)

    results = stdout.each_line.map do |line|
      parsed = JSON.parse(line)
      raise JSON::ParserError unless parsed.is_a?(Hash) && parsed['Raw'].is_a?(String)

      parsed
    rescue JSON::ParserError
      raise 'TruffleHog printed a line that is not a JSON result; its output format may have changed'
    end
    prefer_plain_blocks(results)
  end

  # `Raw` holds only one part of a multi-part credential, such as an OAuth client ID without its secret.
  def secret(result)
    raw_v2 = result['RawV2']
    raw_v2.is_a?(String) && !raw_v2.empty? ? raw_v2 : result.fetch('Raw')
  end

  def detector_name(result)
    result['DetectorName'] == 'CustomRegex' ? result.dig('ExtraData', 'name') : result['DetectorName']
  end

  # HTML can repeat a plain block cut off at a chunk boundary. Only the plain
  # result is checked against complete lines. Keep genuinely decoded blocks.
  def prefer_plain_blocks(results)
    plain = results.filter_map do |result|
      [result['SourceMetadata'], secret(result)] if detector_name(result) == 'DecodedShippedStrings' && result['DecoderName'] == 'PLAIN'
    end.to_set

    results.reject do |result|
      detector_name(result) == 'DecodedShippedStrings' && result['DecoderName'] != 'PLAIN' &&
        plain.include?([result['SourceMetadata'], secret(result)])
    end
  end

  # Messages and error details can quote input bytes. Display only paths matched to shipped files.
  def check_scan_status(stderr, status, paths)
    errors = scan_errors(stderr)
    return if errors.empty? && status.success?

    names = errors.filter_map { |entry| paths[entry['path']] }.uniq.sort
    message = 'TruffleHog could not scan everything'
    message += " in #{names.map(&:inspect).join(', ')}" unless names.empty?
    message += " (#{status})" unless status.success?
    raise message
  end

  # In 3.99.7 some skipped archive chunks are logged only at verbosity 2, even with --fail-on-scan-errors.
  def scan_errors(stderr)
    stderr.each_line.filter_map do |line|
      entry = JSON.parse(line)
      next unless entry.is_a?(Hash)

      entry if entry['level'] == 'error' || entry['msg'] == 'non-critical error processing chunk'
    rescue JSON::ParserError
      nil
    end
  end
end
