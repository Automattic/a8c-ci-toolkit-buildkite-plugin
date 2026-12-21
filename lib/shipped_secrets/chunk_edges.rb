# frozen_string_literal: true

# Discard matches that exist only because TruffleHog cut a longer word at the edge of a chunk.
module ShippedSecrets
  # In TruffleHog 3.99.7, a chunk starts every CHUNK_SIZE bytes and also holds the first PEEK_SIZE bytes of the next one.
  CHUNK_SIZE = 10 * 1024
  PEEK_SIZE = 3 * 1024

  module_function

  # `opaque` files are skipped: the engine may have unpacked them, so its chunks don't line up with their bytes.
  def reject_cut_words(results, opaque: Set.new)
    by_file = results.select { |result| literal_match?(result) }.group_by { |result| result.dig('SourceMetadata', 'Data', 'Filesystem', 'file') }
    cut = by_file.flat_map do |file, matches|
      next [] if opaque.include?(file)

      bytes = File.binread(file)
      by_value = matches.group_by { |result| [detector_name(result), result['Raw']] }
      by_value.select { |(_name, value), reports| cut_word?(bytes, value.b, reports.size) }.values.flatten
    end
    results - cut
  end

  # Whether the reported value appears in the file as is, rather than decoded or assembled from parts.
  def literal_match?(result)
    result['DecoderName'] == 'PLAIN' && detector_name(result) != 'DecodedShippedStrings' && secret(result) == result['Raw']
  end

  # Chunks overlap, so a neighbour holds the whole word. A detector that accepts the value inside
  # that word reports it from there too, which makes more reports than cuts.
  # rubocop:disable-next Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
  def cut_word?(bytes, value, reports)
    cuts = Set.new
    offset = -1
    while (offset = bytes.index(value, offset + 1))
      finish = offset + value.bytesize
      joined_before = offset.positive? && word_continues?(bytes, offset)
      joined_after = word_continues?(bytes, finish)
      return false unless joined_before || joined_after

      cuts << (offset / CHUNK_SIZE) if joined_before && (offset % CHUNK_SIZE).zero?
      cuts << ((finish / CHUNK_SIZE) - 1) if joined_after && finish > CHUNK_SIZE && finish % CHUNK_SIZE == PEEK_SIZE
    end
    reports <= cuts.size
  end

  def word_continues?(bytes, offset)
    bytes.byteslice(offset - 1, 2).match?(/\A\w\w\z/n)
  end
end
