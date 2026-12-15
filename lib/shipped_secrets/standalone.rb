# frozen_string_literal: true

require 'uri'

# Rules for complete shipped strings. TruffleHog evaluates its regexes on byte chunks.
module ShippedSecrets
  module_function

  def each_standalone_value(text)
    text.each_line(chomp: true) do |line|
      detector = standalone_detector(line)
      yield detector, line if detector
    end
  end

  # A random 32-character hex key has fewer distinct digits less than once in ten million.
  MIN_DISTINCT_HEX_DIGITS = 8

  def standalone_detector(value)
    return unless value.ascii_only?

    return 'BareHexKey' if bare_hex_key?(value)

    'URLWithCredentials' if http_credential(value)
  end

  def bare_hex_key?(value)
    value.match?(/\A[0-9a-fA-F]{32,64}\z/) && value.downcase.chars.uniq.size >= MIN_DISTINCT_HEX_DIGITS
  end

  # rubocop:disable-next Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
  def http_credential(value)
    return unless value.ascii_only? && value.match?(%r{\Ahttps?://}i) && value.include?('@')

    uri = URI.parse(value)
    return if uri.host.to_s.empty? || (uri.user.to_s.empty? && uri.password.to_s.empty?)

    [uri.scheme, uri.host.downcase, uri.port, URI::DEFAULT_PARSER.unescape(uri.user.to_s),
     uri.password && URI::DEFAULT_PARSER.unescape(uri.password)]
  rescue URI::InvalidURIError, URI::InvalidComponentError
    nil
  end

  # A chunk edge can turn a prefix or suffix into a finding. Confirm candidates
  # against the complete archive members before asking an owner to approve them.
  def confirm_archive_lines(packaged)
    return if packaged.empty?

    candidates = packaged.transform_values(&:to_a)
    helper = File.join(__dir__, 'archive_lines.py')
    output, _, status = Open3.capture3('python3', '-I', helper, stdin_data: JSON.generate(candidates))
    raise 'Could not confirm standalone findings in packaged resources' unless status.success?

    JSON.parse(output).each do |file, indices|
      lines = candidates.fetch(file)
      (indices ? lines.values_at(*indices) : lines).each { |line| yield file, line }
    end
  end

  def each_resource_line(path, &)
    File.open(path, 'rb') do |io|
      encoding = io.set_encoding_by_bom
      unless encoding
        sample = io.read(4096)
        return true unless sample

        io.rewind
        encoding = resource_encoding(sample, path)
        return false unless encoding
      end
      io.set_encoding(encoding, Encoding::UTF_8, invalid: :replace, undef: :replace) unless encoding == Encoding::BINARY
      io.each_line(&)
      true
    end
  end

  # For BOM-less UTF-16, an ASCII code unit's byte offset identifies the
  # byte order. A text resource can start with non-Latin characters.
  # rubocop:disable-next Metrics/CyclomaticComplexity
  def resource_encoding(sample, path)
    wide = sample.match(/(?:[\t\r\n\x20-\x7e]\x00){2,}/n)
    if wide && (wide.begin(0) <= 1 || %w[.txt .strings .xml .plist].include?(File.extname(path).downcase))
      return wide.begin(0).even? ? Encoding::UTF_16LE : Encoding::UTF_16BE
    end
    return if sample.include?("\0")

    # A compressed file can have a NUL-free header. Allow a UTF-8 sample to
    # end mid-character before treating it as opaque and using the engine.
    utf8 = sample.force_encoding(Encoding::UTF_8)
    Encoding::BINARY if (0..[3, utf8.bytesize].min).any? { |tail| utf8.byteslice(0, utf8.bytesize - tail).valid_encoding? }
  end
end
