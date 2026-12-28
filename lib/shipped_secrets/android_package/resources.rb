# frozen_string_literal: true

require 'fileutils'
require 'open3'

module ShippedSecrets
  class AndroidPackage
    # Keep resource names next to values for TruffleHog. Standalone checks need
    # the values themselves, without XML attributes or resource qualifiers.
    class Resources
      XML_FILE = %w[--file AndroidManifest.xml].freeze

      def initialize(scratch, &observe)
        @scratch = scratch
        @aapt2 = ShippedSecrets.find_aapt2 || raise(Error, 'Android resource scans require aapt2 on PATH or in Android SDK build-tools')
        @observe = observe
      end

      def dump_table(entry, manifest)
        file = package(entry, 0, 'AndroidManifest.xml' => manifest, entry.relative => entry.target)
        dump_context(entry, file, 'resources')
        dump_strings({ file => entry.path }, 'strings')
      end

      # Many apps ship thousands of XML files. AAPT2 prints one string pool per
      # input, in order, so we can share a process and reuse a bounded set of ZIPs.
      def dump_xml(entries)
        entries.each_slice(64) do |batch|
          files = {}
          batch.each_with_index do |(entry, proto), index|
            inputs = { 'AndroidManifest.xml' => entry.target }
            inputs['resources.pb'] = nil if proto
            file = package(entry, index, inputs)
            dump_context(entry, file, 'xmltree', *XML_FILE)
            files[file] = entry.path
          end
          dump_strings(files, 'xmlstrings', *XML_FILE)
        end
      end

      private

      # Both dumps use the same minimal package so a single XML never reloads the full table.
      def package(entry, index, inputs)
        inputs.each do |name, source|
          target = File.join(@scratch, name)
          source ? FileUtils.copy_file(source, target) : File.binwrite(target, '')
        end
        # Writing the archive to stdout starts fresh, even when two inputs have identical timestamps.
        file = File.join(@scratch, "resource-#{index}.zip")
        packed = system(Archive::ZIP_ENV, 'zip', '-0qX', '-', *inputs.keys, chdir: @scratch, in: File::NULL, out: file, err: File::NULL)
        raise Error, "Could not package resource #{entry.path.inspect}" unless packed

        file
      end

      def dump_context(entry, file, command, *)
        success = system(@aapt2, 'dump', command, *, file, in: File::NULL, out: entry.target, err: File::NULL)
        raise Error, "aapt2 dump #{command} failed for #{entry.path.inspect}" unless success
      end

      def dump_strings(files, command, *)
        return unless @observe

        success = Open3.popen2(@aapt2, 'dump', command, *, *files.keys, err: File::NULL) do |stdin, output, process|
          stdin.close
          complete_pools?(output.binmode, files.values) && process.value.success?
        end
        raise Error, "aapt2 dump #{command} failed for #{files.values.map(&:inspect).join(', ')}" unless success
      end

      # AAPT2 prints embedded newlines literally. Only the first line of each
      # string has an index. Check the count so format changes fail the scan.
      def complete_pools?(output, paths)
        path = nil
        index = count = 0
        output.each_line do |line|
          if (header = line[/\AString pool of .*?, (\d+) entries and /, 1])
            return false unless index == count && paths.any?

            path = paths.shift
            count = header.to_i
            index = 0
            next
          end
          return false unless path

          index = observe_pool_line(path, line, index)
        end
        paths.empty? && index == count
      end

      # A continuation can look like the next index. A repeated or skipped
      # index would leave a real value prefixed and hide standalone findings.
      def observe_pool_line(path, line, index)
        if line.delete_prefix!("String ##{index} : ")
          index += 1
        elsif line.match?(/\AString #\d+ : /)
          raise Error, "Ambiguous aapt2 string pool for #{path.inspect}"
        end
        @observe.call(path, line)
        index
      end
    end
  end
end
