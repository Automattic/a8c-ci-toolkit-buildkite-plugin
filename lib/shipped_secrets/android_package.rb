# frozen_string_literal: true

require 'fileutils'
require 'open3'
require 'set'
require 'zlib'

module ShippedSecrets
  # Prepares APK entries and the shipped modules of an Android App Bundle for the filesystem scan.
  class AndroidPackage
    class Error < StandardError; end

    Entry = Data.define(:path, :relative, :manifest, :target, :size, :crc)

    # Info-ZIP also accepts options from the environment, including case-insensitive matching.
    ZIP_ENV = {
      'LC_ALL' => 'C', 'ZIP' => nil, 'ZIPOPT' => nil, 'UNZIP' => nil,
      'UNZIPOPT' => nil, 'ZIPINFO' => nil, 'ZIPINFOOPT' => nil
    }.freeze

    def self.find_aapt2
      sdk = [ENV['ANDROID_HOME'], ENV['ANDROID_SDK_ROOT']].find { |path| path && !path.empty? }
      if sdk
        base = File.join(sdk, 'build-tools')
        versions = Dir.glob('*/aapt2', base: base).filter_map do |tool|
          version = File.dirname(tool)
          version if version.match?(/\A\d+(?:\.\d+)*\z/) && File.executable?(File.join(base, tool))
        end
        latest = versions.max_by { |version| version.split('.').map(&:to_i) }
        return File.join(base, latest, 'aapt2') if latest
      end

      ENV.fetch('PATH').split(File::PATH_SEPARATOR).each do |dir|
        tool = File.join(dir, 'aapt2')
        return tool if File.file?(tool) && File.executable?(tool)
      end
      nil
    end

    def initialize(path, root)
      @path = File.absolute_path(path)
      @root = root
      @scratch = File.join(File.dirname(root), 'resources')
      @bundle = File.extname(path).downcase == '.aab'
      @compiled_xml = Set.new
    end

    def prepare
      Dir.mkdir(@scratch)
      # A literal archive operand avoids Info-ZIP's own wildcard expansion.
      FileUtils.copy_file(@path, File.join(@scratch, 'input.zip'))
      entries = shipped_entries
      @aapt2 = self.class.find_aapt2 || raise(Error, 'Android resource scans require aapt2 on PATH or in Android SDK build-tools')
      table_name = @bundle ? 'resources.pb' : 'resources.arsc'
      tables, others = entries.partition { |entry| entry.relative == table_name }
      extract(entries, include_tables: tables.any?)

      # Resource tables identify compiled XML files even when AAPT2 shortened their paths.
      by_path = entries.to_h { |entry| [entry.path, entry.target] }
      tables.each do |entry|
        dump_resource(entry, %w[resources], { 'AndroidManifest.xml' => by_path.fetch(entry.manifest), entry.relative => entry.target })
        record_compiled_xml(entry.target, entry.path.split('/').first) if @bundle
      end
      others.each { |entry| prepare_entry(entry) }
      by_path.invert
    rescue Error
      raise
    rescue StandardError
      # Parser and system exceptions can include the data being scanned.
      raise Error, 'Could not prepare Android package'
    end

    private

    def archive_members
      # Use zip for the stored spelling. unzip may translate names to the host character set.
      listing = list('zip', '-sf', '-UN=No').split("\n")
      count = listing.pop.to_s[/\ATotal (\d+) entr(?:y|ies) \(/, 1]
      raise Error, 'Could not list Android package' unless listing.shift == 'Archive contains:' && count && listing.size == count.to_i

      rows = list('unzip', '-vqq').split("\n")
      modes = list('unzip', '-Zs-h-t').lines # zipinfo short format, without header or trailer
      raise Error, 'Ambiguous Android package entries' unless rows.size == listing.size && rows.size == modes.size

      files = {}
      seen = Set.new
      rows.each_with_index do |row, index|
        # Uncompressed size and CRC-32, in central-directory order.
        fields = /\A\s*(\d+)\s+.*?\s\d{2}:\d{2} ([[:xdigit:]]{8})  /n.match(row)
        stored = listing[index]
        raise Error, 'Could not read Android package directory' unless fields && stored.start_with?('  ')

        path = stored.byteslice(2..).force_encoding(Encoding::UTF_8)
        path = path.b.encode(Encoding::UTF_8, Encoding::IBM437) unless path.valid_encoding?
        raise Error, 'Invalid Android package entry path' if path.match?(/[[:cntrl:]]/)
        raise Error, 'Duplicate Android package entry' unless seen.add?(path)

        size = fields[1].to_i
        if path.end_with?('/') || modes[index].start_with?('d')
          raise Error, 'Invalid Android package directory' unless path.end_with?('/') && size.zero?
          next
        end
        files[path] = [size, fields[2].hex]
      end
      files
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

    # unzip -p emits members in central-directory order. Check each boundary and
    # checksum before using that member's name, even when two members have the same size.
    def extract(entries, include_tables:)
      args = ['unzip', '-p', '-P', '', 'input.zip']
      if @bundle
        # Select module subdirectories and their resource tables without passing
        # any archive-supplied names as patterns. An unmatched include exits 11.
        args << '*/*/*'
        args << '*/resources.pb' if include_tables
        args.concat(%w[-x BUNDLE-METADATA/* META-INF/*])
      end
      Open3.popen2(ZIP_ENV, *args, chdir: @scratch, err: File::NULL) do |stdin, stream, process|
        stdin.close
        stream.binmode
        entries.each do |entry|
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
        raise Error, 'Invalid ZIP entry contents' unless stream.eof? && process.value.success?
      end
    end

    def shipped_entries
      files = archive_members
      required = @bundle ? %w[BundleConfig.pb base/manifest/AndroidManifest.xml] : %w[AndroidManifest.xml]
      raise Error, 'Missing Android package manifest or bundle configuration' unless required.all? { |name| files.key?(name) }

      files.each_with_index.filter_map do |(path, (size, crc)), index|
        mod, relative = @bundle ? path.split('/', 2) : [nil, path]
        next if relative.nil? || %w[BUNDLE-METADATA META-INF].include?(mod)
        raise Error, 'Invalid Android package entry path' if path.include?("\\") || path.split('/', -1).intersect?(['', '.', '..'])

        manifest = @bundle ? "#{mod}/manifest/AndroidManifest.xml" : 'AndroidManifest.xml'
        raise Error, 'Missing Android module manifest' unless files.key?(manifest)
        next if @bundle && relative != 'resources.pb' && !relative.include?('/') # Play module descriptor.

        # Separate basenames so case-sensitive Android files stay distinct on macOS.
        directory = File.join(@root, index.to_s)
        Dir.mkdir(directory)
        target = File.join(directory, File.basename(path))
        Entry.new(path: path, relative: relative, manifest: manifest, target: target, size: size, crc: crc)
      end
    end

    def prepare_entry(entry)
      header = File.binread(entry.target, 8).to_s
      binary_xml = header.start_with?("\x03\0\x08\0")
      proto_xml = @bundle && (@compiled_xml.include?(entry.path) || entry.relative.match?(%r{\Ares/(?!raw(?:-|/))[^/]+/.*\.xml\z}))
      if entry.path == entry.manifest || binary_xml || proto_xml
        inputs = { 'AndroidManifest.xml' => entry.target }
        inputs['resources.pb'] = nil if @bundle && !binary_xml
        dump_resource(entry, %w[xmltree --file AndroidManifest.xml], inputs)
      elsif header.start_with?("dex\n") || entry.relative.match?(%r{\A(?:dex/)?classes\d*\.dex\z})
        normalize_dex(entry)
      end
    end

    def record_compiled_xml(target, mod)
      File.foreach(target, mode: 'rb') do |line|
        match = /^\s*\(.*?\) \(file\) (.+?) type=protoXML(?:\s|$)/n.match(line)
        next unless match

        path = match[1].force_encoding(Encoding::UTF_8)
        raise Error, 'Invalid compiled XML path' unless path.valid_encoding?

        @compiled_xml << "#{mod}/#{path}"
      end
    end

    def dump_resource(entry, args, inputs)
      # AAPT2 expects a package. Give each invocation only the files it needs, so
      # dumping a single XML never reloads the full resource table.
      inputs.each do |name, source|
        target = File.join(@scratch, name)
        source ? FileUtils.copy_file(source, target) : File.binwrite(target, '')
      end
      package = File.join(@scratch, 'resource.zip')
      # Writing the archive to stdout starts fresh, even when two inputs have identical timestamps.
      unless system(ZIP_ENV, 'zip', '-0qX', '-', *inputs.keys, chdir: @scratch, in: File::NULL, out: package, err: File::NULL)
        raise Error, "Could not package resource #{entry.path.inspect}"
      end
      return if system(@aapt2, 'dump', *args, package, in: File::NULL, out: entry.target, err: File::NULL)

      raise Error, "aapt2 dump #{args.first} failed for #{entry.path.inspect}"
    end

    def normalize_dex(entry)
      data = File.binread(entry.target)
      raise Error, 'Unsupported DEX version' unless data.match?(/\Adex\n0(?:35|37|38|39|40)\x00/n)
      raise Error, 'Invalid DEX header' if data.bytesize < 112

      size, header, endian = data.unpack('x32V3')
      count, table = data.unpack('x56V2')
      table_end = table + (4 * count)
      unless size == data.bytesize && header == 112 && endian == 0x12345678 &&
             table_end <= size && (count.zero? || table >= header)
        raise Error, 'Invalid DEX header'
      end

      # A printable ULEB128 length byte adjacent to a credential changes its digest. Clear only the string length.
      count.times do |index|
        offset = data.unpack1('V', offset: table + (4 * index))
        raise Error, 'Invalid DEX string offset' unless offset.between?(table_end, size - 1)

        5.times do |byte_index|
          byte = data.getbyte(offset + byte_index)
          raise Error, 'Invalid DEX string length' unless byte

          data.setbyte(offset + byte_index, 0)
          break if byte < 128
          raise Error, 'Invalid DEX string length' if byte_index == 4
        end
      end
      File.binwrite(entry.target, data)
    rescue Error => e
      raise Error, "#{entry.path.inspect}: #{e.message}"
    end
  end
end
