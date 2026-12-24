# frozen_string_literal: true

require 'fileutils'
require 'open3'
require 'zlib'

module ShippedSecrets
  class AndroidPackage
    # Read APK and AAB entries without letting the archive choose filesystem paths.
    class Archive
      # Info-ZIP also accepts options from the environment, including case-insensitive matching.
      ZIP_ENV = {
        'LC_ALL' => 'C', 'ZIP' => nil, 'ZIPOPT' => nil, 'UNZIP' => nil,
        'UNZIPOPT' => nil, 'ZIPINFO' => nil, 'ZIPINFOOPT' => nil
      }.freeze

      # @param path [String] path to the source APK or Android App Bundle (AAB)
      # @param scratch [String] existing temporary directory where the archive is copied as `input.zip`
      def initialize(path, scratch)
        @scratch = scratch
        # A literal archive operand avoids Info-ZIP's own wildcard expansion.
        FileUtils.copy_file(path, File.join(scratch, 'input.zip'))
      end

      # @return [Hash{String => Array<Integer>}] file paths in central directory order,
      #   each mapped to `[uncompressed size in bytes, CRC-32]`
      def members
        names = stored_names
        rows = list('unzip', '-vqq').split("\n")
        modes = list('unzip', '-Zs-h-t').lines # zipinfo short format, without header or trailer
        raise Error, 'Ambiguous Android package entries' unless rows.size == names.size && rows.size == modes.size

        files = {}
        names.each_with_index do |path, index|
          size, crc = size_and_crc(rows[index])
          next if directory?(path, modes[index], size)

          files[path] = [size, crc]
        end
        files
      end

      # unzip -p emits members in central-directory order. Check each boundary and
      # checksum before using that member's name, even when two members have the same size.
      #
      # @param entries [Array<AndroidPackage::Entry>] files to write to their target paths, in {#members} order
      # @param bundle [Boolean] true for an AAB, false for an APK
      # @param include_tables [Boolean] whether to include each module's `resources.pb` when extracting an AAB
      # @return [void]
      def extract(entries, bundle:, include_tables:)
        args = ['unzip', '-p', '-P', '', 'input.zip']
        if bundle
          # Never pass archive-supplied names as patterns. An unmatched include exits 11.
          args << '*/*/*'
          args << '*/resources.pb' if include_tables
          args.push('-x', 'BUNDLE-METADATA/*', 'META-INF/*')
        end
        Open3.popen2(ZIP_ENV, *args, chdir: @scratch, err: File::NULL) do |stdin, stream, process|
          stdin.close
          stream.binmode
          entries.each { |entry| extract_entry(stream, entry) }
          raise Error, 'Invalid ZIP entry contents' unless stream.eof? && process.value.success?
        end
      end

      private

      def directory?(path, mode, size)
        return false unless path.end_with?('/') || mode.start_with?('d')
        raise Error, 'Invalid Android package directory' unless path.end_with?('/') && size.zero?

        true
      end

      # Use zip for the stored spelling. unzip may translate names to the host character set.
      def stored_names
        listing = list('zip', '-sf', '-UN=No').split("\n")
        count = listing.pop.to_s[/\ATotal (\d+) entr(?:y|ies) \(/, 1]
        raise Error, 'Could not list Android package' unless listing.shift == 'Archive contains:' && count && listing.size == count.to_i

        names = listing.map { |row| entry_name(row) }
        raise Error, 'Duplicate Android package entry' unless names.uniq.size == names.size

        names
      end

      def entry_name(row)
        raise Error, 'Could not read Android package directory' unless row.start_with?('  ')

        path = row.byteslice(2..).force_encoding(Encoding::UTF_8)
        path = path.b.encode(Encoding::UTF_8, Encoding::IBM437) unless path.valid_encoding?
        raise Error, 'Invalid Android package entry path' if path.match?(/[[:cntrl:]]/)

        path
      end

      def size_and_crc(row)
        fields = /\A\s*(\d+)\s+.*?\s\d{2}:\d{2} ([[:xdigit:]]{8})  /n.match(row)
        raise Error, 'Could not read Android package directory' unless fields

        [fields[1].to_i, fields[2].hex]
      end

      def list(command, *flags)
        output, _, status = Open3.capture3(ZIP_ENV, command, *flags, 'input.zip', chdir: @scratch, binmode: true)
        # Without Unicode support (including Apple's zip), the default already emits the stored bytes.
        return list('zip', '-sf') if flags.include?('-UN=No') && status.exitstatus == 16

        raise Error, 'Could not list Android package' unless status.success?

        output
      rescue Errno::ENOENT
        raise Error, "Android scans require #{command} on PATH"
      end

      def extract_entry(stream, entry)
        remaining = entry.size
        crc = 0
        File.open(entry.target, 'wb') do |output|
          while remaining.positive?
            bytes = stream.read([remaining, 65_536].min)
            raise Error, "Invalid ZIP entry contents for #{entry.path.inspect}" unless bytes

            output.write(bytes)
            crc = Zlib.crc32(bytes, crc)
            remaining -= bytes.bytesize
          end
        end
        raise Error, "Invalid ZIP entry contents for #{entry.path.inspect}" unless crc == entry.crc
      end
    end
  end
end
