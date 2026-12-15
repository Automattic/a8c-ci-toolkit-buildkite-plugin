# frozen_string_literal: true

require 'json'
require 'open3'

# Run the pinned engine and translate its diagnostics without logging input contents.
module ShippedSecrets
  module_function

  def run_trufflehog(trufflehog, root, dumps_dir, exclude:, sources:)
    command = [
      trufflehog, 'filesystem', root, dumps_dir,
      '--config', DETECTORS,
      '--exclude-paths', exclude,
      # TruffleHog otherwise keeps whichever decoder reports a match first.
      '--deduplication-cache-size=0',
      '--log-level=2', '--no-verification', '--no-ignore-tag', '--no-update', '--json', '--fail-on-scan-errors'
    ]
    stdout, stderr, status = Open3.capture3(*command)
    check_scan_status(stderr, status, root, sources)

    results = stdout.each_line.map do |line|
      parsed = JSON.parse(line)
      raise JSON::ParserError unless parsed.is_a?(Hash) && parsed['Raw'].is_a?(String)

      parsed
    rescue JSON::ParserError
      raise 'TruffleHog printed a line that is not a JSON result; its output format may have changed'
    end
    prefer_plain_blocks(results)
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
  def check_scan_status(stderr, status, root, sources)
    errors = scan_errors(stderr)
    return if errors.empty? && status.success?

    names = shipped_names(errors, root, sources)
    message = 'TruffleHog could not scan everything'
    message += " in #{names.join(', ')}" unless names.empty?
    message += " (#{status})" unless status.success?
    raise message
  end

  def shipped_names(errors, root, sources)
    paths = errors.filter_map do |entry|
      path = entry['path']
      sources.fetch(path, path)
    end
    return [] if paths.empty?

    (shipped_files(root) & paths).map { |file| file.delete_prefix("#{root}/").inspect }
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
