# frozen_string_literal: true

require 'json'
require 'open3'

# Prepare text for the detectors from shipped Apple binary formats.
module ShippedSecrets
  MACH_O_MAGICS = ["\xCF\xFA\xED\xFE", "\xCE\xFA\xED\xFE", "\xCA\xFE\xBA\xBE"].map(&:b).freeze
  # ASCII credential text can also appear as alternating printable and NUL bytes in UTF-16.
  # Keep both forms in file order so detector keywords stay near their values.
  # Three-character runs include built-in detector keywords such as "box" and "mux".
  PRINTABLE_RUN = /[\t\r\n\x20-\x7e]{3,}|[\t\r\n\x20-\x7e](?:\x00[\t\r\n\x20-\x7e]){2,}/n

  module_function

  def binary_format(path)
    header = File.binread(path, 8).to_s
    return :mach_o if MACH_O_MAGICS.include?(header.byteslice(0, 4))

    :binary_plist if header == 'bplist00'
  end

  def xml_plist?(path)
    return false unless File.extname(path).downcase == '.plist'

    File.binread(path, 4096).match?(/\A(?:\xef\xbb\xbf)?\s*<(?:\?xml\b[^>]*>\s*)?(?:!DOCTYPE[^>]*>\s*)?plist[\s>]/n)
  end

  # TruffleHog (seen on 3.99.7) misreads Mach-O files as brotli and drops them, so scan their strings instead.
  # Xcode's `strings` stops before `__LINKEDIT`, hence the in-process regex.
  def dump_strings(binary, destination, &block)
    File.open(destination, 'w') { |file| write_strings(binary, file, &block) }
  end

  def write_strings(binary, file)
    bytes = File.binread(binary)
    offset = 0
    while (run = PRINTABLE_RUN.match(bytes, offset))
      text = run[0]
      decoded = text.delete("\0")
      # The shared byte can belong to either encoding. Keep the standalone word next to the preceding keyword.
      shared = offset.positive? && run.begin(0) == offset && text.include?("\0")
      file.puts(decoded[1..]) if shared && decoded.size > 3
      file.puts(decoded)
      # For standalone findings, the preceding ASCII run owns its last byte.
      yield(shared ? decoded[1..] : decoded) if block_given?
      offset = run.end(0) - 1
    end
  end

  def shipped_files(root)
    files = Dir.glob('**/*', File::FNM_DOTMATCH, base: root).map { |name| File.join(root, name) }
    files.select! { |path| File.file?(path) && !File.symlink?(path) }
    raise ArgumentError, "No files to scan in #{root}" if files.empty?

    files
  end

  def prepare_dumps(root, dumps_dir, &observe)
    sources = {}
    plists = {}
    shipped_files(root).each_with_index do |path, index|
      case binary_format(path)
      when :mach_o
        dump = File.join(dumps_dir, "#{index}.txt")
        dump_strings(path, dump) { |value| observe&.call(path, value) }
        sources[dump] = path
      when :binary_plist
        plists[File.join(dumps_dir, "#{index}.plist")] = path
      else
        if xml_plist?(path)
          plists[File.join(dumps_dir, "#{index}.plist")] = path
        elsif observe
          each_resource_line(path) { |line| observe.call(path, line) }
        end
      end
    end
    return sources if plists.empty?

    decode_plists(plists, root)
    plists.each do |directory, path|
      write_plist_strings(directory) { |value| observe&.call(path, value) }
      Dir.each_child(directory) { |name| sources[File.join(directory, name)] = path }
    end
    sources
  end

  def decode_plists(plists, root)
    helper = File.join(__dir__, 'dump_binary_plists.py')
    failed_dump, _, status = Open3.capture3('python3', '-I', helper, stdin_data: JSON.generate(plists))
    return if status.success?

    reason = status.exitstatus == 3 ? 'Binary plist expansion limit exceeded' : 'Could not decode binary plist'
    raise "#{reason}: #{plists.fetch(failed_dump.chomp, root)}"
  end

  def write_plist_strings(directory, &block)
    manifest = File.join(directory, 'values.jsonl')
    File.open(File.join(directory, 'strings.txt'), 'w') do |output|
      File.foreach(manifest) do |line|
        value = JSON.parse(line)
        if value.is_a?(Integer)
          # Keep the data object's printable strings near its plist key as well as scanning its bytes separately.
          write_strings(File.join(directory, "#{value}.bin"), output, &block)
        else
          output.puts(value)
          yield value if block
        end
      end
    end
    File.unlink(manifest)
  end
end
