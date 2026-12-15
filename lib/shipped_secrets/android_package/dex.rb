# frozen_string_literal: true

module ShippedSecrets
  class AndroidPackage
    # A printable ULEB128 length byte next to a credential changes its digest.
    # Clear only the length prefixes, preserving printable bytes outside the string pool.
    module Dex
      module_function

      def normalize(entry)
        data = File.binread(entry.target)
        raise Error, 'Unsupported DEX version' unless data.match?(/\Adex\n0(?:35|37|38|39|40)\x00/n)
        raise Error, 'Invalid DEX header' if data.bytesize < 112

        count, table = string_table(data)
        table_end = table + (4 * count)
        count.times do |index|
          offset = data.unpack1('V', offset: table + (4 * index))
          raise Error, 'Invalid DEX string offset' unless offset.between?(table_end, data.bytesize - 1)

          clear_length(data, offset)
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
        5.times do |index|
          byte = data.getbyte(offset + index)
          break unless byte

          data.setbyte(offset + index, 0)
          return data if byte < 128
        end
        raise Error, 'Invalid DEX string length'
      end
    end
  end
end
