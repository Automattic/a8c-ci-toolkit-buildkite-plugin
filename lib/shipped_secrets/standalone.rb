# frozen_string_literal: true

# Rules for complete shipped strings. TruffleHog evaluates its regexes on byte chunks.
module ShippedSecrets
  module_function

  def standalone_detector(value)
    return unless value.ascii_only?

    return 'BareHexKey' if value.match?(/\A[0-9a-fA-F]{32,64}\z/)
    return 'URLWithCredentials' if value.match?(%r{\Ahttps?://[^/\s@]+@[^/\s]+/\S*\z})
  end

  def each_resource_line(path)
    File.open(path, 'rb') do |io|
      encoding = io.set_encoding_by_bom
      unless encoding
        sample = io.read(4096).to_s
        io.rewind
        # A BOM is optional. Recognise an initial run of ASCII code units in either byte order.
        encoding = case sample
                   when /\A(?:[\x09\x0a\x0d\x20-\x7e]\x00){2}/n then Encoding::UTF_16LE
                   when /\A(?:\x00[\x09\x0a\x0d\x20-\x7e]){2}/n then Encoding::UTF_16BE
                   end
        return if !encoding && sample.include?("\0")
      end
      io.set_encoding(encoding, Encoding::UTF_8, invalid: :replace, undef: :replace) if encoding
      io.each_line { |line| yield line }
    end
  end
end
