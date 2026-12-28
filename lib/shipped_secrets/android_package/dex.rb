# frozen_string_literal: true

module ShippedSecrets
  class AndroidPackage
    # A printable ULEB128 length byte next to a credential changes its digest.
    # Clear only the length prefixes, preserving printable bytes outside the string pool.
    module Dex
      MAGIC = /\Adex\n\d{3}\x00/n

      module_function

      def normalize(entry)
        data = File.binread(entry.target)
        raise Error, 'Unsupported DEX version' unless data.match?(/\Adex\n0(?:35|37|38|39|40)\x00/n)
        raise Error, 'Invalid DEX header' if data.bytesize < 112

        count, table = string_table(data)
        # String IDs are sorted by value. Visit their data in file order so
        # overlapping entries cannot turn part of a literal into a length prefix.
        minimum = table + (4 * count)
        data.unpack("V#{count}", offset: table).sort!.each do |offset|
          raise Error, 'Invalid DEX string offset' unless offset.between?(minimum, data.bytesize - 1)

          minimum = clear_length(data, offset)
        end
        File.binwrite(entry.target, data)
      rescue Error => e
        raise Error, "#{entry.path.inspect}: #{e.message}"
      end

      def string_table(data)
        size, header, endian = data.unpack('x32V3')
        count, table = data.unpack('x56V2')
        raise Error, 'Invalid DEX header' unless size == data.bytesize && header == 112 && endian == 0x12345678
        raise Error, 'Invalid DEX header' if table + (4 * count) > size || (count.positive? && table < header)

        [count, table]
      end

      def clear_length(data, offset)
        length = 0
        5.times do |index|
          byte = data.getbyte(offset + index)
          break unless byte

          length |= (byte & 0x7f) << (7 * index)
          data.setbyte(offset + index, 0)
          return after_string(data, offset + index + 1, length) if byte < 128
        end
        raise Error, 'Invalid DEX string length'
      end

      def after_string(data, start, length)
        finish = data.index("\0", start)
        raise Error, 'Invalid DEX string terminator' unless finish

        # In modified UTF-8 each UTF-16 code unit starts with a non-continuation byte.
        units = data.byteslice(start...finish).count("^\x80-\xbf".b)
        raise Error, 'Invalid DEX string length' unless units == length

        finish + 1
      end
    end
  end
end
