# frozen_string_literal: true

require 'fileutils'
require 'open3'
require 'tmpdir'
require 'zlib'
require_relative '../../lib/shipped_secrets/baseline'
require_relative '../../lib/shipped_secrets/scanner'

# Inputs for the `scan_shipped_secrets` specs.
module ShippedSecretsFixtures
  BIN = File.expand_path('../../bin/scan_shipped_secrets', __dir__)
  MACH_O_HEADER = "\xCF\xFA\xED\xFE\x0C\x00\x00\x01".b
  # Shaped like a Zendesk API token; not a real one. Letters only so the fixture exercises the contextual detector.
  FAKE_TOKEN = Digest::SHA256.hexdigest('synthetic scanner fixture')[0, 40].tr('0-9a-f', 'g-v')
  # Shaped like a bare hex API key; not a real one.
  FAKE_HEX_KEY = Digest::SHA256.hexdigest('synthetic hex key fixture')[0, 32]
  BINARY = "#{MACH_O_HEADER}#{"\0" * 64}zendesk\0#{FAKE_TOKEN}\0".b

  def scan(*inputs, baseline:, trufflehog: 'trufflehog', chdir: Dir.pwd)
    Open3.capture2e({ 'RBENV_VERSION' => nil }, BIN, '--trufflehog', trufflehog, '--baseline', baseline, *inputs, chdir: chdir)
  end

  def write(dir, name, content)
    path = File.join(dir, name)
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, content)
    path
  end

  def write_plist_fixture(app, kind, value: '')
    path = File.join(app, 'Shared.plist')
    FileUtils.mkdir_p(app)
    _, status = Open3.capture2('python3', '-I', File.join(__dir__, 'plist_fixture.py'), kind, path, stdin_data: value)
    raise 'Could not create plist fixture' unless status.success?
  end

  def empty_baseline(dir)
    write(dir, 'baseline.yml', '[]')
  end

  def stub_trufflehog(dir, command)
    trufflehog = write(dir, 'trufflehog', "#!/bin/sh\n#{command}\nexit 0\n")
    File.chmod(0o755, trufflehog)
    trufflehog
  end

  def fake_app(dir, name)
    app = File.join(dir, name)
    write(app, File.basename(name, '.app'), BINARY)
    app
  end

  def fake_archive(dir, binary_path: 'Products/Applications/demo.app/demo')
    write_zip(File.join(dir, 'demo.xcarchive.zip'), {
                'demo.xcarchive/Products/Applications/demo.app/Info.plist' => '<plist/>',
                "demo.xcarchive/#{binary_path}" => BINARY
              })
  end

  def fake_ipa(dir)
    write_zip(File.join(dir, 'demo.ipa'), { 'Payload/demo.app/demo' => BINARY })
  end

  # A product installer like the one a Mac App Store export produces, built from `files` installed at `/`.
  def fake_pkg(dir, files)
    root = File.join(dir, 'pkgroot')
    files.each { |name, content| write(root, name, content) }
    yield root if block_given?
    component = File.join(dir, 'component.pkg')
    product = File.join(dir, 'demo.pkg')
    [
      ['pkgbuild', '--quiet', '--root', root, '--identifier', 'com.example.demo', '--version', '1', '--install-location', '/', component],
      ['productbuild', '--quiet', '--package', component, product]
    ].each do |command|
      output, status = Open3.capture2e(*command)
      raise "#{command.first} failed: #{output}" unless status.success?
    end
    product
  end

  def trufflehog_available?
    return true if system('command -v trufflehog > /dev/null')
    raise 'trufflehog is not on the PATH, and TRUFFLEHOG_REQUIRED is set' if ENV['TRUFFLEHOG_REQUIRED']

    false
  end

  # Writing stored entries directly lets fixtures control name encoding, duplicates and directory order.
  def write_zip(destination, entries, reverse_directory: false)
    File.open(destination, 'wb') do |io|
      central = entries.map do |name, data|
        offset = io.pos
        crc = Zlib.crc32(data)
        flags = name.encoding == Encoding::UTF_8 && !name.ascii_only? ? 0x800 : 0
        io.write([0x04034b50, 20, flags, 0, 0, 0, crc, data.bytesize, data.bytesize, name.bytesize, 0].pack('VvvvvvVVVvv'), name, data)
        [0x02014b50, 20, 20, flags, 0, 0, 0, crc, data.bytesize, data.bytesize, name.bytesize, 0, 0, 0, 0, 0, offset].pack('VvvvvvvVVVvvvvvVV') + name.b
      end
      central.reverse! if reverse_directory
      central = central.join
      directory_offset = io.pos
      io.write(central)
      io.write([0x06054b50, 0, 0, entries.size, entries.size, central.bytesize, directory_offset, 0].pack('VvvvvVVv'))
    end
    destination
  end
end
