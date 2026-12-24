# frozen_string_literal: true

# Discard matches that exist only because TruffleHog cut a longer word at the edge of a chunk.
module ShippedSecrets
  # In TruffleHog 3.99.7, a chunk starts every CHUNK_SIZE bytes and also holds the first PEEK_SIZE bytes of the next one.
  CHUNK_SIZE = 10 * 1024
  PEEK_SIZE = 3 * 1024

  # Only these patterns require word boundaries at both ends of a fixed-length key.
  # Other detectors can legitimately match inside a word, or need a keyword outside the overlap.
  WORD_DETECTORS = %w[Box ZendeskShapedToken].freeze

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
    result['DecoderName'] == 'PLAIN' && WORD_DETECTORS.include?(detector_name(result)) && secret(result) == result['Raw']
  end

  # Keep the finding if any occurrence is a complete word or the cuts cannot explain every report.
  # rubocop:disable-next Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
  def cut_word?(bytes, value, reports)
    # Only matches shorter than the overlap can be dropped. The neighbouring
    # chunk then sees the match and the bytes on both sides.
    return false if value.bytesize >= PEEK_SIZE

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
