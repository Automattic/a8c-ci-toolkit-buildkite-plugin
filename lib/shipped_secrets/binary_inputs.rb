# frozen_string_literal: true

require 'json'
require 'open3'
require_relative 'standalone'

# Prepare text for the detectors from shipped binary formats.
module ShippedSecrets
  MACH_O_MAGICS = ["\xCF\xFA\xED\xFE", "\xCE\xFA\xED\xFE", "\xCA\xFE\xBA\xBE"].map(&:b).freeze
  # ASCII credential text can also appear as alternating printable and NUL bytes in UTF-16.
  # Keep both forms in file order so detector keywords stay near their values.
  # Three-character runs include built-in detector keywords such as "box" and "mux".
  PRINTABLE_RUN = /[\t\r\n\x20-\x7e]{3,}|[\t\r\n\x20-\x7e](?:\x00[\t\r\n\x20-\x7e]){2,}/n

  module_function

  def binary_format(path, android: false)
    header = File.binread(path, 8).to_s
    if android
      return :android_binary if header.start_with?("\x7fELF") || header.match?(AndroidPackage::Dex::MAGIC)
    elsif MACH_O_MAGICS.include?(header.byteslice(0, 4))
      return :mach_o
    end

    return :binary_plist if header == 'bplist00'

    :xml_plist if xml_plist?(path)
  end

  # TruffleHog (seen on 3.99.7) misreads Mach-O files as brotli and drops them, so scan their strings instead.
  # Xcode's `strings` stops before `__LINKEDIT`, hence the in-process regex.
  def dump_strings(binary, destination, &)
    File.open(destination, 'w') { |file| write_strings(binary, file, &) }
  end

  # rubocop:disable-next Metrics/CyclomaticComplexity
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

  # rubocop:disable-next Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
  def prepare_dumps(root, dumps_dir, opaque: Set.new, paths: nil, android: false, &observe)
    sources = {}
    plists = {}
    files = paths&.keys || shipped_files(root)
    files.each_with_index do |path, index|
      case binary_format(path, android: android)
      when :mach_o, :android_binary
        dump = File.join(dumps_dir, "#{index}.txt")
        dump_strings(path, dump) { |value| observe&.call(path, value) }
        sources[dump] = path
      when :binary_plist, :xml_plist
        plists[File.join(dumps_dir, "#{index}.plist")] = path
      else
        next unless observe

        text = with_resource_text(path) do |io|
          io.each_line { |line| observe.call(path, line) }
        end
        opaque << path unless text
      end
    end
    return sources if plists.empty?

    decode_plists(plists, root, android_paths: android ? paths : nil)
    plists.each do |directory, path|
      write_plist_strings(directory) { |value| observe&.call(path, value) }
      Dir.each_child(directory) do |name|
        file = File.join(directory, name)
        sources[file] = path
        opaque << file if File.extname(name) == '.bin'
      end
    end
    sources
  end

  def decode_plists(plists, root, android_paths: nil)
    helper = File.join(__dir__, 'dump_binary_plists.py')
    failed_dump, _, status = Open3.capture3('python3', '-I', helper, stdin_data: JSON.generate(plists))
    return if status.success?

    path = plists.fetch(failed_dump.chomp, root)
    xml = File.file?(path) && xml_plist?(path)
    reason = if status.exitstatus == 3
               xml ? 'XML plist expansion limit exceeded' : 'Binary plist expansion limit exceeded'
             else
               xml ? 'Could not decode XML plist' : 'Could not decode binary plist'
             end
    raise AndroidPackage::Error, "#{reason}: #{android_paths.fetch(path, 'unknown entry').inspect}" if android_paths

    raise "#{reason}: #{path}"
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
