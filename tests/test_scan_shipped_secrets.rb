#!/usr/bin/env ruby
# frozen_string_literal: true

require 'rspec'
require 'rubygems/package'
require_relative 'scan_shipped_secrets/support'
require_relative 'scan_shipped_secrets/android_fixture'

context 'scan_shipped_secrets building blocks' do
  include ShippedSecretsFixtures

  let(:dir) { Dir.mktmpdir }
  after { FileUtils.remove_entry(dir) }

  it 'digests a value as a SHA-256 prefix' do
    expect(ShippedSecrets.digest('hello')).to eq('2cf24dba5fb0a30e')
  end

  it 'gives secrets sharing an ID different digests' do
    first = { 'Raw' => 'client-id', 'RawV2' => 'client-id:secret-one' }
    second = { 'Raw' => 'client-id', 'RawV2' => 'client-id:secret-two' }

    expect(ShippedSecrets.digest(ShippedSecrets.secret(first))).not_to eq(ShippedSecrets.digest(ShippedSecrets.secret(second)))
  end

  it 'fingerprints a single-part secret by Raw' do
    expect(ShippedSecrets.secret({ 'Raw' => 'AIzaKey', 'RawV2' => '' })).to eq('AIzaKey')
    expect(ShippedSecrets.secret({ 'Raw' => 'AIzaKey' })).to eq('AIzaKey')
  end

  it 'recognises Mach-O files by their magic' do
    expect(ShippedSecrets.binary_format(write(dir, 'app', "#{ShippedSecretsFixtures::MACH_O_HEADER}rest"))).to eq(:mach_o)
    expect(ShippedSecrets.binary_format(write(dir, 'Info.plist', '<?xml version="1.0"?>'))).to be_nil
    expect(ShippedSecrets.binary_format(write(dir, 'empty', ''))).to be_nil
  end

  it 'counts distinct hex digits without regard to case' do
    expect(ShippedSecrets.bare_hex_key?('012345aA' * 4)).to be(false)
    expect(ShippedSecrets.bare_hex_key?('012345aB' * 4)).to be(true)
  end

  it 'ignores duplicate decoded fragments in either order and keeps HTML-only matches elsewhere' do
    app = File.join(File.realpath(dir), 'demo.app')
    key = ShippedSecretsFixtures::FAKE_HEX_KEY
    text = write(app, 'build.txt', "build-#{key}")
    html = write(app, 'index.html', "<div>#{key}</div>")
    both = write(app, 'both.html', "build-#{key}\n<div>#{key}</div>")
    result = lambda do |path, decoder, line = 1|
      { DetectorName: 'CustomRegex', ExtraData: { name: 'DecodedShippedStrings' }, Raw: key,
        DecoderName: decoder, SourceMetadata: { Data: { Filesystem: { file: path, line: line } } } }.to_json
    end

    rows = [result.call(text, 'PLAIN'), result.call(text, 'HTML'), result.call(html, 'HTML'),
            result.call(both, 'PLAIN'), result.call(both, 'HTML', 2)]
    [rows, rows.reverse].each do |results|
      trufflehog = stub_trufflehog(dir, <<~SH)
        echo "$@" | grep -q -- '--deduplication-cache-size=0' || exit 1
        cat <<'JSON'
        #{results.join("\n")}
        JSON
      SH
      output, status = scan(app, baseline: empty_baseline(dir), trufflehog: trufflehog)

      expect(status.exitstatus).to eq(1), output
      expect(output).to include("BareHexKey  #{ShippedSecrets.digest(key)}  demo.app/index.html",
                                "BareHexKey  #{ShippedSecrets.digest(key)}  demo.app/both.html")
      expect(output).not_to include('demo.app/build.txt')
    end
  end

  it 'discards a value only when chunks that cut its word account for every report' do
    edge = ShippedSecrets::CHUNK_SIZE + ShippedSecrets::PEEK_SIZE
    cut_at_end = "#{' ' * (edge - 5)}valueTail"
    cut_at_start = "#{' ' * (ShippedSecrets::CHUNK_SIZE - 4)}Headvalue"

    overlap = 'a' * ShippedSecrets::PEEK_SIZE
    expect(ShippedSecrets.cut_word?("#{' ' * ShippedSecrets::CHUNK_SIZE}#{overlap}Tail", overlap, 1)).to be false
    expect(ShippedSecrets.cut_word?(cut_at_end, 'value', 1)).to be true
    expect(ShippedSecrets.cut_word?(cut_at_start, 'value', 1)).to be true
    expect(ShippedSecrets.cut_word?("#{cut_at_start}Tail", 'value', 1)).to be false
    expect(ShippedSecrets.cut_word?(cut_at_end, 'value', 2)).to be false
    expect(ShippedSecrets.cut_word?(" #{cut_at_end}", 'value', 1)).to be false
    expect(ShippedSecrets.cut_word?("#{cut_at_end} value", 'value', 1)).to be false
  end

  it 'leaves unpacked and decoded matches alone even when the original bytes line up with a cut' do
    value = 'a' * 32
    padding = ShippedSecrets::CHUNK_SIZE + ShippedSecrets::PEEK_SIZE - value.size
    path = write(dir, 'resource', "#{' ' * padding}#{value}Tail")
    plain = { 'DetectorName' => 'Box', 'DecoderName' => 'PLAIN', 'Raw' => value,
              'SourceMetadata' => { 'Data' => { 'Filesystem' => { 'file' => path } } } }
    decoded = plain.merge('DecoderName' => 'BASE64')

    expect(ShippedSecrets.reject_cut_words([plain, decoded])).to eq([decoded])
    expect(ShippedSecrets.reject_cut_words([plain], opaque: Set[path])).to eq([plain])
  end

  it 'keeps unlisted detectors and unexpected match lengths at a chunk edge' do
    value = 'a' * 32
    at_edge = lambda do |raw|
      path = write(dir, "resource-#{raw.size}", "#{' ' * (ShippedSecrets::CHUNK_SIZE - 1)}Z#{raw} ")
      { 'DetectorName' => 'Box', 'DecoderName' => 'PLAIN', 'Raw' => raw,
        'SourceMetadata' => { 'Data' => { 'Filesystem' => { 'file' => path } } } }
    end
    result = at_edge.call(value)
    unknown = result.merge('DetectorName' => 'Other')
    shorter = at_edge.call(value.chop)
    combined = result.merge('RawV2' => "#{value}:second-part")

    expect(ShippedSecrets.reject_cut_words([result, unknown, shorter, combined])).to eq([unknown, shorter, combined])
  end

  it 'retains an engine finding when a packaged resource cannot be confirmed' do
    path = write(dir, 'resource.zip', "PK\x03\x04truncated")
    key = ShippedSecretsFixtures::FAKE_HEX_KEY

    expect { |result| ShippedSecrets.confirm_archive_lines({ path => Set[key] }, &result) }.to yield_with_args(path, key)
  end

  it 'keeps engine findings for unknown binary members even when a directory looks like a font' do
    path = write_zip(File.join(dir, 'resource.zip'), { 'fonts.ttf/unknown' => "\0" * 64 })
    key = ShippedSecretsFixtures::FAKE_HEX_KEY

    expect { |result| ShippedSecrets.confirm_archive_lines({ path => Set[key] }, &result) }.to yield_with_args(path, key)
  end

  it 'retains a finding when ZIP name truncation would make a text member look like a font' do
    key = ShippedSecretsFixtures::FAKE_HEX_KEY
    path = write_zip(File.join(dir, 'resource.zip'), { "file.ttf\0.txt" => key })

    expect { |result| ShippedSecrets.confirm_archive_lines({ path => Set[key] }, &result) }.to yield_with_args(path, key)
  end

  it 'confirms complete lines alongside skipped assets in tar archives' do
    key = ShippedSecretsFixtures::FAKE_HEX_KEY
    path = File.join(dir, 'resources.tar')
    File.open(path, 'wb') do |file|
      Gem::Package::TarWriter.new(file) do |tar|
        tar.add_file('icon.icns', 0o644) { |io| io.write("icns\0\0\0\x08") }
        tar.add_file('rows.txt', 0o644) { |io| io.write("build-#{key.reverse}\n#{key}\n") }
      end
    end

    candidates = { path => Set[key, key.reverse] }
    expect { |result| ShippedSecrets.confirm_archive_lines(candidates, &result) }.to yield_successive_args([path, key])
  end

  it 'keeps standalone three-character detector keywords in a strings dump' do
    binary = write(dir, 'app', "#{ShippedSecretsFixtures::MACH_O_HEADER}ab\0box\0mux\0zendesk\0\x01\x02#{ShippedSecretsFixtures::FAKE_TOKEN}\0")
    dump = File.join(dir, 'dump.txt')

    ShippedSecrets.dump_strings(binary, dump)

    expect(File.readlines(dump, chomp: true)).to eq(['box', 'mux', 'zendesk', ShippedSecretsFixtures::FAKE_TOKEN])
  end

  %w[UTF-16LE UTF-16BE].each do |encoding|
    it "keeps a #{encoding} word intact after non-Latin characters with printable bytes" do
      binary = write(dir, 'app', ShippedSecretsFixtures::MACH_O_HEADER + '你好ReleaseChannel'.encode(encoding).b)
      dump = File.join(dir, 'strings')
      ShippedSecrets.dump_strings(binary, dump)

      expect(File.readlines(dump, chomp: true)).to include('ReleaseChannel')
    end
  end

  it 'keeps an ASCII string intact next to UTF-16 text' do
    binary = write(dir, 'demo', "#{ShippedSecretsFixtures::MACH_O_HEADER}a\0b\0c\0Plaintext")
    dump = File.join(dir, 'strings')
    ShippedSecrets.dump_strings(binary, dump)

    expect(File.readlines(dump, chomp: true)).to include('Plaintext')
  end

  it 'refuses a baseline entry without a reason' do
    baseline = write(dir, 'baseline.yml', "- detector: X\n  digest: abc\n")

    expect { ShippedSecrets.load_baseline(baseline) }.to raise_error(ArgumentError, /missing reason/)
  end

  it 'refuses a baseline digest that YAML reads as an integer' do
    baseline = write(dir, 'baseline.yml', "- detector: X\n  digest: 1234567890123456\n  reason: Parses as an Integer.\n")

    expect { ShippedSecrets.load_baseline(baseline) }.to raise_error(ArgumentError, /must be 16 hex characters/)
  end

  it 'loads a quoted all-digit digest' do
    baseline = write(dir, 'baseline.yml', "- detector: X\n  digest: '1234567890123456'\n  reason: Quoted.\n")

    expect(ShippedSecrets.load_baseline(baseline).digests).to eq(Set[%w[X 1234567890123456]])
  end

  it 'approves a finding only when both detector and digest match' do
    baseline = ShippedSecrets::Baseline.new(digests: Set[%w[ZendeskShapedToken abc]], path_rules: [])
    finding = ->(detector, digest) { ShippedSecrets::Finding.new(detector: detector, digest: digest, path: 'x') }

    expect(ShippedSecrets.approved?(finding.call('ZendeskShapedToken', 'abc'), baseline)).to be true
    expect(ShippedSecrets.approved?(finding.call('ZendeskShapedToken', 'def'), baseline)).to be false
    expect(ShippedSecrets.approved?(finding.call('Other', 'abc'), baseline)).to be false
  end

  context 'with path entries' do
    let(:excepted) { 'aaaaaaaaaaaaaaaa' }
    let(:baseline) do
      ShippedSecrets.load_baseline(write(dir, 'baseline.yml', <<~YAML))
        - detector: BareHexKey
          path: "**/DOCore.framework/RestrictedEntryIDs.plist"
          except: ["#{excepted.capitalize}"]
          reason: Entry IDs.
      YAML
    end
    let(:finding) do
      lambda do |path, detector: 'BareHexKey', digest: 'bbbbbbbbbbbbbbbb'|
        ShippedSecrets::Finding.new(detector: detector, digest: digest, path: path)
      end
    end

    it 'approves the detector in the matching file wherever the input puts it' do
      %w[
        Applications/Demo.app/Frameworks/DOCore.framework/RestrictedEntryIDs.plist
        Demo.app/Frameworks/DOCore.framework/RestrictedEntryIDs.plist
        component.pkg/Payload/Applications/Demo.app/Contents/Frameworks/DOCore.framework/RestrictedEntryIDs.plist
      ].each do |path|
        expect(ShippedSecrets.approved?(finding.call(path), baseline)).to be(true), path
      end
    end

    it 'keeps other detectors, other files and excepted digests unapproved' do
      path = 'Demo.app/Frameworks/DOCore.framework/RestrictedEntryIDs.plist'

      expect(ShippedSecrets.approved?(finding.call(path, detector: 'URLWithCredentials'), baseline)).to be false
      expect(ShippedSecrets.approved?(finding.call('Demo.app/Frameworks/DOCore.framework/Other.plist'), baseline)).to be false
      expect(ShippedSecrets.approved?(finding.call(path, digest: excepted), baseline)).to be false
    end

    it 'lets a digest entry approve a value its path entry excepts' do
      baseline.digests << ['BareHexKey', excepted]
      path = 'Demo.app/Frameworks/DOCore.framework/RestrictedEntryIDs.plist'

      expect(ShippedSecrets.approving_rule(finding.call(path, digest: excepted), baseline)).to eq(:digest)
    end

    it 'refuses an entry with both a digest and a path' do
      entry = "- detector: X\n  digest: aaaaaaaaaaaaaaaa\n  path: '**/x'\n  reason: Both.\n"

      expect { ShippedSecrets.load_baseline(write(dir, 'both.yml', entry)) }.to raise_error(ArgumentError, /either a digest or a path/)
    end

    it 'refuses except on a digest entry and malformed except digests' do
      on_digest = "- detector: X\n  digest: aaaaaaaaaaaaaaaa\n  except: [bbbbbbbbbbbbbbbb]\n  reason: Except.\n"
      malformed = "- detector: X\n  path: '**/x'\n  except: [nope]\n  reason: Malformed.\n"

      expect { ShippedSecrets.load_baseline(write(dir, 'on_digest.yml', on_digest)) }.to raise_error(ArgumentError, /only applies to a path entry/)
      expect { ShippedSecrets.load_baseline(write(dir, 'malformed.yml', malformed)) }.to raise_error(ArgumentError, /16 hex characters/)
    end
  end
end

context 'scan_shipped_secrets on input that must not pass as clean' do
  include ShippedSecretsFixtures

  let(:dir) { Dir.mktmpdir }
  after { FileUtils.remove_entry(dir) }

  it 'reports a setup error when the caller cannot start Ruby' do
    ruby = write(dir, 'ruby', "#!/bin/sh\necho 'requested Ruby is not installed' >&2\nexit 1\n")
    File.chmod(0o755, ruby)

    output, status = Open3.capture2e({ 'PATH' => "#{dir}:#{ENV.fetch('PATH')}" }, ShippedSecretsFixtures::BIN,
                                     '--trufflehog', 'trufflehog', '--baseline', empty_baseline(dir), fake_app(dir, 'demo.app'))

    expect(status.exitstatus).to eq(2), output
    expect(output).to include('requested Ruby is not installed')
  end

  it 'runs the scanner with the Ruby selected by the calling directory' do
    ruby = write(dir, 'ruby', "#!/bin/sh\ncat .selected-ruby\n")
    recorder = write(dir, 'selected ruby', "#!/bin/sh\nprintf '%s\\n' \"$@\"\n")
    File.chmod(0o755, ruby, recorder)
    write(dir, '.selected-ruby', recorder)

    output, status = Open3.capture2e({ 'PATH' => "#{dir}:#{ENV.fetch('PATH')}" }, ShippedSecretsFixtures::BIN,
                                     '--trufflehog', 'trufflehog', 'demo.app', chdir: dir)

    expect(status.exitstatus).to eq(0), output
    expect(output.lines.map(&:chomp)).to include(end_with('/lib/scan_shipped_secrets.rb'), 'demo.app')
  end

  it 'fails when TruffleHog logs a file it could not read' do
    trufflehog = stub_trufflehog(dir, %q(echo '{"level":"error","msg":"error reading chunk","path":"private test data","error":"private test data"}' >&2))

    output, status = scan(fake_archive(dir), baseline: empty_baseline(dir), trufflehog: trufflehog)

    expect(status.exitstatus).to eq(2), output
    expect(output).to include('TruffleHog could not scan everything')
    expect(output).not_to include('private test data')
  end

  it 'maps scanner errors on a generated strings file back to the shipped binary' do
    trufflehog = stub_trufflehog(dir, <<~SH)
      echo '{"level":"error","msg":"private details"}' >&2
      ruby -rjson -e 'puts({ level: "error", path: ARGV.fetch(0) }.to_json)' "$3"/*.txt >&2
    SH
    output, status = scan(fake_app(dir, 'demo.app'), baseline: empty_baseline(dir), trufflehog: trufflehog)

    expect(status.exitstatus).to eq(2), output
    expect(output).to include('could not scan everything in "demo"')
    expect(output).not_to include('private details')
  end

  it 'rejects a finding with an unknown source without printing the supplied path' do
    result = { Raw: 'private value', SourceMetadata: { Data: { Filesystem: { file: 'private path' } } } }
    trufflehog = stub_trufflehog(dir, "echo '#{result.to_json}'")
    output, status = scan(fake_app(dir, 'demo.app'), baseline: empty_baseline(dir), trufflehog: trufflehog)

    expect(status.exitstatus).to eq(2), output
    expect(output).to include('outside the scan inputs')
    expect(output).not_to include('private value', 'private path')
  end

  it 'identifies an invalid baseline entry without logging its contents' do
    baseline = write(dir, 'baseline.yml', "- detector: X\n  digest: private-test-data\n  reason: Fixture.\n")
    output, status = scan(fake_app(dir, 'demo.app'), baseline: baseline)

    expect(status.exitstatus).to eq(2), output
    expect(output).to include("Baseline entry 1 in #{baseline}")
    expect(output).not_to include('private-test-data')
  end

  it 'rejects a misspelled except field without printing the entry' do
    baseline = write(dir, 'baseline.yml', <<~YAML)
      - detector: BareHexKey
        path: "**/IDs.txt"
        excpet: ["aaaaaaaaaaaaaaaa"]
        reason: private-test-data
    YAML

    output, status = scan(fake_app(dir, 'demo.app'), baseline: baseline, trufflehog: stub_trufflehog(dir, ''))

    expect(status.exitstatus).to eq(2), output
    expect(output).to include('Baseline entry 1', 'unknown field')
    expect(output).not_to include('private-test-data')
  end

  it 'fails when TruffleHog prints a line that is not JSON' do
    trufflehog = stub_trufflehog(dir, "echo 'Found unverified result'")

    output, status = scan(fake_archive(dir), baseline: empty_baseline(dir), trufflehog: trufflehog)

    expect(status.exitstatus).to eq(2), output
    expect(output).to include('not a JSON result')
  end

  ['{"level":"error","msg":"boom"}', '{"Raw":null}', '[]'].each do |json|
    it "fails when TruffleHog prints JSON without a Raw value: #{json}" do
      trufflehog = stub_trufflehog(dir, "echo '#{json}'")

      output, status = scan(fake_archive(dir), baseline: empty_baseline(dir), trufflehog: trufflehog)

      expect(status.exitstatus).to eq(2), output
      expect(output).to include('not a JSON result')
    end
  end

  it 'fails on an archive it cannot unzip' do
    output, status = scan(write(dir, 'broken.xcarchive.zip', 'not a zip'), baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(2), output
  end

  it 'fails on an archive with two shipped roots' do
    archive = write_zip(File.join(dir, 'ambiguous.zip'), { 'A.xcarchive/Products/one' => 'a', 'Payload/two' => 'b' })
    output, status = scan(archive, baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(2), output
    expect(output).to include('found 2')
  end

  it 'requires a shipped root to resolve to a directory strictly inside the extracted archive' do
    extracted = File.join(dir, 'archive')
    Dir.mkdir(extracted)
    sibling = File.join(dir, 'archive-sibling')
    Dir.mkdir(sibling)
    payload = File.join(extracted, 'Payload')
    file = write(extracted, 'resource', 'fixture')
    [sibling, extracted, file].each do |target|
      File.symlink(target, payload)
      expect { ShippedSecrets.archive_root(extracted, 'test.ipa') }.to raise_error(ArgumentError, /shipped directory inside/)
      File.unlink(payload)
    end
  end

  it 'fails when a bundle contains no files' do
    app = File.join(dir, 'demo.app')
    Dir.mkdir(app)
    output, status = scan(app, baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(2), output
    expect(output).to include('No files to scan')
  end

  ['[private-test-data', 'private-test-data', '- private-test-data'].each do |yaml|
    it "keeps invalid YAML and entry types out of the log for #{yaml.inspect}" do
      output, status = scan(fake_app(dir, 'demo.app'), baseline: write(dir, 'baseline.yml', yaml))

      expect(status.exitstatus).to eq(2), output
      expect(output).not_to include('private-test-data')
    end
  end

  it 'fails without a baseline' do
    output, status = Open3.capture2e(ShippedSecretsFixtures::BIN, '--trufflehog', 'trufflehog', fake_app(dir, 'demo.app'))

    expect(status.exitstatus).to eq(2), output
    expect(output).to include('--baseline')
  end

  it 'handles help and input errors before installing TruffleHog' do
    inputs = File.join(dir, 'build')
    write(inputs, 'README.txt', 'ordinary directory')
    baseline = empty_baseline(dir)
    { ['--help'] => [0, 'Usage:'], ['--unknown'] => [2, 'invalid option'],
      ['--baseline', baseline, inputs] => [2, 'Expected a .app directory'] }.each do |args, (code, message)|
      output, status = Open3.capture2e(ShippedSecretsFixtures::BIN, *args)
      expect(status.exitstatus).to eq(code), output
      expect(output).to include(message)
      expect(output).not_to include('Installing TruffleHog')
    end
  end

  it 'reports an incomplete scan if shared plist values exceed the expansion budget' do
    app = File.join(dir, 'demo.app')
    write_plist_fixture(app, 'budget')
    output, status = scan(app, baseline: empty_baseline(dir), trufflehog: stub_trufflehog(dir, 'exit 0'))

    expect(status.exitstatus).to eq(2), output
    expect(output).to include('Binary plist expansion limit exceeded', 'Shared.plist')
    expect(output).not_to include('sample metadata')
  end

  it 'names an unreadable XML plist without printing its contents' do
    app = File.join(dir, 'demo.app')
    write(app, 'Bad.plist', '<plist><dict><key>private-test-data</key>')
    output, status = scan(app, baseline: empty_baseline(dir), trufflehog: stub_trufflehog(dir, 'exit 0'))

    expect(status.exitstatus).to eq(2), output
    expect(output).to include('Could not decode XML plist', 'Bad.plist')
    expect(output).not_to include('private-test-data')
  end

  it 'fails closed without logging data from an unreadable binary plist' do
    app = File.join(dir, 'demo.app')
    write(app, 'Bad.plist', 'bplist00private-test-data')
    output, status = scan(app, baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(2), output
    expect(output).to include('Bad.plist')
    expect(output).not_to include('private-test-data')
  end
end

context 'scan_shipped_secrets with TruffleHog' do
  include ShippedSecretsFixtures

  let(:dir) { Dir.mktmpdir }
  after { FileUtils.remove_entry(dir) }
  before { skip 'trufflehog is not installed' unless trufflehog_available? }

  let(:token_digest) { ShippedSecrets.digest(ShippedSecretsFixtures::FAKE_TOKEN) }

  it 'opens only the named archive when a sibling matches its bracket pattern' do
    archive = write_zip(File.join(dir, 'Build[QA].ipa'), { 'Payload/demo.app/Info.txt' => 'clean' })
    write_zip(File.join(dir, 'BuildQ.ipa'), { 'Payload/other.app/demo' => ShippedSecretsFixtures::BINARY })
    output, status = scan(archive, baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(0), output
    expect(output).to include(%(#{archive.inspect} → "Payload/"))
    expect(output).to include('0 approved finding(s), 0 not in the baseline.')
  end

  it 'scans and cleans up an extracted read-only resource directory' do
    archive = File.join(dir, 'readonly.ipa')
    script = <<~PYTHON
      import stat, sys, zipfile
      with zipfile.ZipFile(sys.argv[1], 'w') as archive:
          folder = zipfile.ZipInfo('Payload/Demo.app/ReadOnly/')
          folder.external_attr = ((stat.S_IFDIR | 0o555) << 16) | 0x10
          archive.writestr(folder, b'')
          archive.writestr(folder.filename + 'config.json', sys.stdin.buffer.read())
    PYTHON
    _, generated = Open3.capture2('python3', '-I', '-c', script, archive, stdin_data: JSON.generate(zendesk: ShippedSecretsFixtures::FAKE_TOKEN))
    expect(generated).to be_success
    output, status = scan(archive, baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(1), output
    expect(output).to include("ZendeskShapedToken  #{token_digest}  Demo.app/ReadOnly/config.json")
  end

  it 'matches findings to legacy ZIP filenames even when unzip writes non-UTF-8 bytes' do
    skip 'macOS cannot extract invalid UTF-8 filenames' if RUBY_PLATFORM.include?('darwin')
    resource = 'Payload/Demo.app/Grüße.txt'.encode('IBM437').b
    archive = write_zip(File.join(dir, 'legacy.ipa'), { resource => "zendesk #{ShippedSecretsFixtures::FAKE_TOKEN}" })
    output, status = scan(archive, baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(1), output
    system('unzip', '-q', archive, '-d', dir, exception: true)
    filename = Dir.children(File.join(dir, 'Payload/Demo.app')).fetch(0)
    expect(output).to include("ZendeskShapedToken  #{token_digest}  Demo.app/#{ShippedSecrets.trufflehog_path(filename)}")
  end

  # Some unzip builds transcode legacy names. Write the bytes directly to
  # exercise TruffleHog's handling of invalid UTF-8 on every Linux agent.
  context 'with raw legacy ZIP filenames' do
    let(:app) { File.join(dir, 'Demo.app') }

    before do
      skip 'macOS cannot create invalid UTF-8 filenames' if RUBY_PLATFORM.include?('darwin')
      Dir.mkdir(app)
    end

    it 'keeps the path used by existing baseline rules' do
      write(app, 'Grüße.txt'.encode('IBM437').b, "zendesk #{ShippedSecretsFixtures::FAKE_TOKEN}")
      path = 'Demo.app/Gr❗e.txt'
      output, status = scan(app, baseline: empty_baseline(dir))
      expect(status.exitstatus).to eq(1), output
      expect(output).to include("ZendeskShapedToken  #{token_digest}  #{path}")

      rule = { 'detector' => 'ZendeskShapedToken', 'path' => path, 'reason' => 'Legacy fixture.' }
      output, status = scan(app, baseline: write(dir, 'approved.yml', [rule].to_yaml))
      expect(status.exitstatus).to eq(0), output
      expect(output).to include("1 ZendeskShapedToken finding(s) by path #{path}")
    end

    it 'confirms complete lines inside nested archives' do
      key = ShippedSecretsFixtures::FAKE_HEX_KEY
      write_zip(File.join(app, 'Grüße.zip'.encode('IBM437').b), { 'config.txt' => key })

      output, status = scan(app, baseline: empty_baseline(dir))
      expect(status.exitstatus).to eq(1), output
      expect(output).to include("BareHexKey  #{ShippedSecrets.digest(key)}  Demo.app/Gr❗e.zip")
      expect(output).not_to include(key)
    end

    it 'rejects ambiguous filenames before applying path approvals' do
      %w[Grüße Größe].each do |name|
        write(app, "#{name}.txt".encode('IBM437').b, "zendesk #{ShippedSecretsFixtures::FAKE_TOKEN}")
      end
      output, status = scan(app, baseline: empty_baseline(dir))
      expect(status.exitstatus).to eq(2), output
      expect(output).to include('Ambiguous filenames')
      expect(output).not_to include(ShippedSecretsFixtures::FAKE_TOKEN)
    end
  end

  it 'reports UTF-8 app and archive paths under a C locale' do
    resource = 'Payload/Café.app/Réglages.json'
    app = File.dirname(write(dir, resource, JSON.generate(zendesk: ShippedSecretsFixtures::FAKE_TOKEN)))
    archive = File.join(dir, 'Été.ipa')
    # Store only the file. Some Python versions encode explicit directory entries differently.
    script = <<~PYTHON
      import sys, zipfile
      with zipfile.ZipFile(sys.argv[1], 'w') as archive:
          archive.write(sys.argv[2])
    PYTHON
    expect(system('python3', '-I', '-c', script, archive, resource, chdir: dir)).to be(true)
    [app, archive].each do |input|
      output, status = Open3.capture2e({ 'LC_ALL' => 'C' }, ShippedSecretsFixtures::BIN, '--trufflehog', 'trufflehog', '--baseline', empty_baseline(dir), input)
      expect(status.exitstatus).to eq(1), output
      expect(output).to include("ZendeskShapedToken  #{token_digest}  Café.app/Réglages.json")
    end
  end

  it 'fails closed and names every password-protected resource that the pinned engine skips' do
    app = File.join(dir, 'demo.app')
    # A ZIP containing only sample.txt ("ordinary synthetic fixture"), created with zip -X -P public-test-fixture.
    encrypted = File.binread(File.join(__dir__, 'scan_shipped_secrets/fixtures/password-protected.zip'))
    write(app, 'Resources/Manual.zip', encrypted)
    write(app, 'Resources/Guide.zip', encrypted)
    output, status = scan(app, baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(2), output
    expect(output).to include('could not scan everything in "Resources/Guide.zip", "Resources/Manual.zip"')
  end

  %w[UTF-8 UTF-16LE UTF-16BE].each do |encoding|
    it "preserves multiline #{encoding} service-account JSON in a Mach-O" do
      app = File.join(dir, 'demo.app')
      fixture = { type: 'service_account', client_email: 'scanner-fixture@example.invalid',
                  auth_provider_x509_cert_url: 'https://example.invalid/cert', private_key: 'synthetic fixture only' }
      json = JSON.pretty_generate(fixture, indent: "\t").gsub("\n", "\r\n")
      write(app, 'demo', ShippedSecretsFixtures::MACH_O_HEADER + json.encode(encoding).b)
      output, status = scan(app, baseline: empty_baseline(dir))

      expect(status.exitstatus).to eq(1), output
      expect(output).to match(%r{UNAPPROVED  GCP  [a-f0-9]{16}  demo\.app/demo$})
      expect(output).not_to include('synthetic fixture only', 'scanner-fixture@example.invalid')
    end
  end

  it 'fails on a token in a shipped binary, without printing it' do
    output, status = scan(fake_archive(dir), baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(1), output
    expect(output).to include("UNAPPROVED  ZendeskShapedToken  #{token_digest}  Applications/demo.app/demo")
    expect(output).not_to include(ShippedSecretsFixtures::FAKE_TOKEN)
  end

  it 'approves a file of IDs by path, reports the count, and still fails on an excepted value' do
    ids = (1..40).map { |n| Digest::SHA256.hexdigest("synthetic entry id #{n}")[0, 32] }
    key = ShippedSecretsFixtures::FAKE_HEX_KEY
    ipa = write_zip(File.join(dir, 'demo.ipa'), {
                      'Payload/demo.app/Frameworks/DOCore.framework/RestrictedEntryIDs.txt' => "#{(ids + [key]).join("\n")}\n",
                      'Payload/demo.app/config.txt' => "#{ids.first}\n"
                    })
    baseline = write(dir, 'baseline.yml', <<~YAML)
      - detector: BareHexKey
        path: "**/DOCore.framework/RestrictedEntryIDs.txt"
        except: ["#{ShippedSecrets.digest(key).upcase}"]
        reason: Entry IDs.
    YAML

    output, status = scan(ipa, baseline: baseline)

    expect(status.exitstatus).to eq(1), output
    expect(output).to include('40 approved finding(s), 2 not in the baseline.',
                              '  approved    40 BareHexKey finding(s) by path **/DOCore.framework/RestrictedEntryIDs.txt',
                              "UNAPPROVED  BareHexKey  #{ShippedSecrets.digest(key)}  demo.app/Frameworks/DOCore.framework/RestrictedEntryIDs.txt",
                              "UNAPPROVED  BareHexKey  #{ShippedSecrets.digest(ids.first)}  demo.app/config.txt")
    expect(output).not_to include(key)
  end

  context 'with a .pkg installer' do
    before { skip 'pkgbuild and pkgutil need macOS' unless RUBY_PLATFORM.include?('darwin') }

    it 'scans every component the installer would install' do
      key = ShippedSecretsFixtures::FAKE_HEX_KEY
      pkg = fake_pkg(dir, {
                       'Applications/demo.app/Contents/MacOS/demo' => ShippedSecretsFixtures::BINARY,
                       'Library/Demo/config.txt' => "#{key}\n"
                     })

      output, status = scan(pkg, baseline: empty_baseline(dir))

      expect(status.exitstatus).to eq(1), output
      expect(output).to include(%(#{pkg.inspect} → Expanded installer),
                                "ZendeskShapedToken  #{token_digest}  ",
                                "BareHexKey  #{ShippedSecrets.digest(key)}  ")
      expect(output).to match(%r{ZendeskShapedToken  \h{16}  \S*Payload/Applications/demo\.app/Contents/MacOS/demo$})
      expect(output).to match(%r{BareHexKey  \h{16}  \S*Payload/Library/Demo/config\.txt$})
      expect(output).not_to include(key)
    end

    it 'fails closed on an installer without an app' do
      pkg = fake_pkg(dir, { 'Library/Demo/config.txt' => 'clean' })

      output, status = scan(pkg, baseline: empty_baseline(dir))

      expect(status.exitstatus).to eq(2), output
      expect(output).to include("Expected an app inside #{pkg}")
    end

    it 'rejects an installer whose only .app entries are a file and a symlink to a directory' do
      pkg = fake_pkg(dir, { 'Library/Demo/config.txt' => 'clean', 'Applications/File.app' => 'clean' }) do |root|
        File.symlink('../Library/Demo', File.join(root, 'Applications/Link.app'))
      end

      output, status = scan(pkg, baseline: empty_baseline(dir))

      expect(status.exitstatus).to eq(2), output
      expect(output).to include("Expected an app inside #{pkg}")
    end
  end

  it 'fails closed on a .pkg without macOS pkgutil' do
    skip 'pkgutil is available on macOS' if File.executable?(ShippedSecrets::PKGUTIL)
    pkg = write(dir, 'demo.pkg', 'xar!')

    output, status = scan(pkg, baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(2), output
    expect(output).to include("Scanning #{pkg} needs macOS's /usr/sbin/pkgutil")
  end

  it 'fails on a bare hex key in a shipped binary, without printing it' do
    key = ShippedSecretsFixtures::FAKE_HEX_KEY
    app = File.join(dir, 'demo.app')
    write(app, 'demo', "#{ShippedSecretsFixtures::MACH_O_HEADER}apiKey\0#{key}\0")

    output, status = scan(app, baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(1), output
    expect(output).to include("UNAPPROVED  BareHexKey  #{ShippedSecrets.digest(key)}  demo.app/demo")
    expect(output).not_to include(key)
  end

  it 'ignores low-variety hex runs such as zero padding' do
    key = ShippedSecretsFixtures::FAKE_HEX_KEY
    zeros = '0' * 36
    pattern = 'deadbeef' * 4
    app = File.join(dir, 'demo.app')
    write(app, 'demo', "#{ShippedSecretsFixtures::MACH_O_HEADER}#{zeros}\0#{pattern}\0apiKey\0#{key}\0")

    output, status = scan(app, baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(1), output
    expect(output).to include("UNAPPROVED  BareHexKey  #{ShippedSecrets.digest(key)}  demo.app/demo",
                              '0 approved finding(s), 1 not in the baseline.')
  end

  it 'reports a hex value next to zendesk once, as a bare hex key' do
    key = Digest::SHA256.hexdigest('synthetic hex Zendesk fixture')[0, 40]
    app = File.join(dir, 'demo.app')
    write(app, 'demo', "#{ShippedSecretsFixtures::MACH_O_HEADER}zendesk\0#{key}\0")

    output, status = scan(app, baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(1), output
    expect(output).to include("UNAPPROVED  BareHexKey  #{ShippedSecrets.digest(key)}  demo.app/demo")
    expect(output).to include('0 approved finding(s), 1 not in the baseline.')
  end

  it 'keeps the contextual Zendesk finding in a resource with no standalone hex match' do
    key = Digest::SHA256.hexdigest('synthetic contextual hex fixture')[0, 40]
    app = File.join(dir, 'demo.app')
    write(app, 'config.json', JSON.generate(zendesk: key))
    write(app, 'other.txt', key)

    output, status = scan(app, baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(1), output
    expect(output).to include("ZendeskShapedToken  #{ShippedSecrets.digest(key)}  demo.app/config.json",
                              "BareHexKey  #{ShippedSecrets.digest(key)}  demo.app/other.txt",
                              '0 approved finding(s), 2 not in the baseline.')
  end

  it 'ignores hex that is part of a longer string' do
    app = File.join(dir, 'demo.app')
    key = ShippedSecretsFixtures::FAKE_HEX_KEY
    write(app, 'demo', "#{ShippedSecretsFixtures::MACH_O_HEADER}build-#{key}\0#{key[0, 31]}\0")

    output, status = scan(app, baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(0), output
  end

  it 'ignores hex that the UTF-16 decoder assembles from scattered bytes' do
    app = File.join(dir, 'demo.app')
    # Shaped like the block index at the end of a compiled asset catalog: big-endian offsets and lengths.
    # Vary the lengths so the padding filter alone cannot make this test pass.
    index = ShippedSecretsFixtures::FAKE_HEX_KEY.bytes.each_with_index.map do |length, i|
      [0x000af5e0 + (0x40 * i), length].pack('N2')
    end.join
    write(app, 'Assets.car', index)

    output, status = scan(app, baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(0), output
  end

  it 'reports every distinct hex value in a dense shipped plist' do
    keys = Array.new(160) { |index| Digest::SHA256.hexdigest("synthetic plist row #{index}")[0, 32] }
    script = 'import plistlib, sys; sys.stdout.buffer.write(plistlib.dumps(sys.stdin.read().splitlines(), fmt=plistlib.FMT_BINARY))'
    plist, status = Open3.capture2('python3', '-I', '-c', script, stdin_data: keys.join("\n"), binmode: true)
    expect(status).to be_success
    app = File.join(dir, 'demo.app')
    write(app, 'Settings.plist', plist)

    output, status = scan(app, baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(1), output
    expect(output.scan(%r{UNAPPROVED  BareHexKey  (\h{16})  demo\.app/Settings\.plist}).flatten)
      .to match_array(keys.map { |key| ShippedSecrets.digest(key) })
    expect(output).not_to include(*keys)
  end

  it 'finds a standalone value in XML plists across prologs and encodings' do
    key = ShippedSecretsFixtures::FAKE_HEX_KEY
    app = File.join(dir, 'demo.app')
    script = 'import plistlib, sys; sys.stdout.buffer.write(plistlib.dumps({"client": sys.stdin.read()}))'
    plist, status = Open3.capture2('python3', '-I', '-c', script, stdin_data: key)
    expect(status).to be_success
    write(app, 'Settings.plist', plist)
    xml = "<plist><string>#{key}</string></plist>"
    write(app, 'Comment.plist', "\n<!-- <client> #{'x' * 4096} -->\n#{xml}")
    write(app, 'Doctype.plist', "<!DOCTYPE plist>\n#{xml}")
    write(app, 'Little.plist', "\uFEFF#{xml}".encode('UTF-16LE'))
    write(app, 'Big.plist', "\uFEFF#{xml}".encode('UTF-16BE'))
    write(app, 'Empty.plist', '')

    output, status = scan(app, baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(1), output
    %w[Settings Comment Doctype Little Big].each do |name|
      expect(output).to include("UNAPPROVED  BareHexKey  #{ShippedSecrets.digest(key)}  demo.app/#{name}.plist")
    end
  end

  it 'retains findings in engine-decoded resources, including a dense nested ZIP' do
    keys = Array.new(160) { |index| Digest::SHA256.hexdigest("synthetic packaged row #{index}")[0, 32] }
    app = File.join(dir, 'demo.app')
    write(app, 'encoded.txt', [keys.first].pack('m0'))
    write(app, 'packed.gz', Zlib.gzip(keys.first))
    write_zip(File.join(app, 'nested.zip'), { 'rows.txt' => [keys.first, 'example', *keys.drop(1)].join("\n") })

    output, status = scan(app, baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(1), output
    expect(output).to include("BareHexKey  #{ShippedSecrets.digest(keys.first)}  demo.app/encoded.txt",
                              "BareHexKey  #{ShippedSecrets.digest(keys.first)}  demo.app/packed.gz")
    expect(output.scan(%r{UNAPPROVED  BareHexKey  (\h{16})  demo\.app/nested\.zip}).flatten)
      .to match_array(keys.map { |key| ShippedSecrets.digest(key) })
    expect(output).not_to include(*keys)
  end

  it 'ignores build and checksum fragments alongside fonts and keeps standalone keys' do
    labels = Array.new(2500) { |index| "build-#{Digest::SHA256.hexdigest("build #{index}")}" }
    app = File.join(dir, 'demo.app')
    write(app, 'labels.txt', labels.join("\n"))
    checksums = Array.new(2000) { |index| Digest::SHA512.hexdigest("public checksum #{index}") }
    pixel = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jZQAAAABJRU5ErkJggg=='.unpack1('m0')
    entries = {
      'pixel.png' => pixel,
      'labels.txt' => ["#{'x' * 511}é", *labels].join("\n"),
      'SHA512SUMS' => checksums.join("\n")
    }
    write_zip(File.join(app, 'Labels.zip'), entries)
    entries['fonts/body.TTF'] = "\x00\x01\x00\x00"
    write_zip(File.join(app, 'WithFont.zip'), entries)
    key = ShippedSecretsFixtures::FAKE_HEX_KEY
    write_zip(File.join(app, 'WithKey.zip'), entries.merge('settings.ttf.txt' => key))

    output, status = scan(app, baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(1), output
    expect(output).to include("UNAPPROVED  BareHexKey  #{ShippedSecrets.digest(key)}  demo.app/WithKey.zip",
                              '0 approved finding(s), 1 not in the baseline.')
    expect(output).not_to include(key)
  end

  context 'with a word that crosses a chunk boundary' do
    let(:symbol) { '$s6Sodium9SecretBoxVAA14NonceGeneratorAAMc' }
    let(:fragment) { symbol[1, 32] }
    let(:app) { File.join(dir, 'demo.app') }

    # Text in which the first chunk ends after the first `size` characters of `word`.
    def cut_after(size, word)
      lead = "SecretBox\n"
      padding = ShippedSecrets::CHUNK_SIZE + ShippedSecrets::PEEK_SIZE - size - lead.size
      "#{'filler text '.ljust(padding - 1, '. ')}\n#{lead}#{word}\n#{"more filler\n" * 2000}"
    end

    it 'keeps the only JWT report when the token is longer than the overlap' do
      # Synthetic claims and a dummy signature. Only the first chunk sees the header.
      data = Array.new(36) { |i| Digest::SHA256.hexdigest("fixture #{i}") }.join
      parts = [{ alg: 'RS256', typ: 'JWT' }, { sub: 'demo-user', data: data }]
      encoded = parts.map { |part| [part.to_json].pack('m0').tr('+/', '-_').delete('=') }
      prefix = (encoded + [Digest::SHA256.hexdigest('synthetic JWT fixture')]).join('.')
      write(app, 'long.txt', cut_after(prefix.bytesize, "#{prefix}Tail"))

      output, status = scan(app, baseline: empty_baseline(dir))

      expect(status.exitstatus).to eq(1), output
      expect(output).to include("UNAPPROVED  JWT  #{ShippedSecrets.digest(prefix)}  demo.app/long.txt")
    end

    it 'keeps a Square key even if only the previous chunk includes its keyword' do
      key = "EAAA#{Digest::SHA256.hexdigest('synthetic square')[0, 60]}"
      label = 'square_'
      write(app, 'square.txt', "#{' '.ljust(ShippedSecrets::CHUNK_SIZE - label.size, '. ')}#{label}#{key}\n")

      output, status = scan(app, baseline: empty_baseline(dir))

      expect(status.exitstatus).to eq(1), output
      expect(output).to include("UNAPPROVED  Square  #{ShippedSecrets.digest(key)}  demo.app/square.txt")
    end

    it 'keeps a Stripe match that the detector also accepts inside a word' do
      key = "sk_live_#{Digest::SHA256.hexdigest('synthetic edge fixture')[0, 24]}"
      write(app, 'stripe.txt', cut_after(key.size, "#{key}_tail"))

      output, status = scan(app, baseline: empty_baseline(dir))

      expect(status.exitstatus).to eq(1), output
      expect(output).to include("UNAPPROVED  Stripe  #{ShippedSecrets.digest(key)}  demo.app/stripe.txt")
    end

    # Confirm the real engine still cuts the fixture at the expected offset.
    def raw_matches(detector, value)
      dumps = File.join(dir, 'dumps')
      Dir.mkdir(dumps)
      binary = File.join(app, 'demo')
      ShippedSecrets.dump_strings(binary, File.join(dumps, 'demo.txt')) if File.file?(binary)
      raw = ShippedSecrets.run_trufflehog('trufflehog', app, dumps, exclude: write(dir, 'exclude', '/demo$'), paths: {})
      raw.filter_map do |row|
        File.basename(row.dig('SourceMetadata', 'Data', 'Filesystem', 'file')) if ShippedSecrets.detector_name(row) == detector && row['Raw'] == value
      end
    end

    it 'ignores a Zendesk-shaped suffix created at the start of a chunk' do
      suffix = ShippedSecretsFixtures::FAKE_TOKEN
      text = "#{' '.ljust(ShippedSecrets::CHUNK_SIZE - 1, '. ')}Z#{suffix} zendesk\n"
      write(app, 'suffix.txt', text)
      expect(raw_matches('ZendeskShapedToken', suffix)).to eq(['suffix.txt'])

      output, status = scan(app, baseline: empty_baseline(dir))

      expect(status.exitstatus).to eq(0), output
    end

    it 'ignores the part of a symbol that looks like a credential' do
      text = "#{cut_after(33, symbol)}SecretBox\n#{symbol}\n"
      write(app, 'symbols.txt', text)
      write(app, 'demo', ShippedSecretsFixtures::MACH_O_HEADER + text.tr("\n", "\0").b)

      expect(raw_matches('Box', fragment)).to contain_exactly('symbols.txt', 'demo.txt')

      output, status = scan(app, baseline: empty_baseline(dir))

      expect(status.exitstatus).to eq(0), output
      expect(output).to include('0 approved finding(s), 0 not in the baseline.')
    end

    it 'reports the same value when it is a whole word at the edge' do
      write(app, 'symbols.txt', cut_after(32, fragment))

      output, status = scan(app, baseline: empty_baseline(dir))

      expect(status.exitstatus).to eq(1), output
      expect(output).to include("UNAPPROVED  Box  #{ShippedSecrets.digest(fragment)}  demo.app/symbols.txt")
    end

    it 'reports the value when it is also a whole word elsewhere in the file' do
      write(app, 'symbols.txt', "#{cut_after(33, symbol)}SecretBox\n#{fragment}\n")

      output, status = scan(app, baseline: empty_baseline(dir))

      expect(status.exitstatus).to eq(1), output
      expect(output).to include("UNAPPROVED  Box  #{ShippedSecrets.digest(fragment)}  demo.app/symbols.txt")
    end
  end

  it 'finds the same complete line in plain and UTF-16 resources' do
    app = File.join(dir, 'demo.app')
    key = ShippedSecretsFixtures::FAKE_HEX_KEY
    text = "title\r\n#{key}\r\ndone\r\n"
    write(app, 'ascii.txt', text)
    { 'UTF-16LE' => "\xff\xfe".b, 'UTF-16BE' => "\xfe\xff".b }.each do |encoding, bom|
      write(app, "#{encoding}.txt", bom + text.encode(encoding).b)
      write(app, "#{encoding}-no-bom.txt", "設定\n#{text}".encode(encoding).b)
    end

    output, status = scan(app, baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(1), output
    expect(output.scan("UNAPPROVED  BareHexKey  #{ShippedSecrets.digest(key)}  demo.app/").size).to eq(5)
    expect(output).to include('0 approved finding(s), 5 not in the baseline.')
  end

  it 'reports only the stored hex key where ASCII meets a UTF-16 Mach-O string' do
    key = ShippedSecretsFixtures::FAKE_HEX_KEY
    app = File.join(dir, 'demo.app')
    write(app, 'demo', ShippedSecretsFixtures::MACH_O_HEADER + "labelValue\0".b + key.encode('UTF-16LE').b + "\0\0".b)

    output, status = scan(app, baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(1), output
    expect(output).to include("UNAPPROVED  BareHexKey  #{ShippedSecrets.digest(key)}  demo.app/demo",
                              '0 approved finding(s), 1 not in the baseline.')
  end

  it 'fails on a URL with credentials before its host, without printing them' do
    url = "https://#{ShippedSecretsFixtures::FAKE_HEX_KEY}@errors.example.com/42"
    app = File.join(dir, 'demo.app')
    write(app, 'demo', "#{ShippedSecretsFixtures::MACH_O_HEADER}dsn\0#{url}\0")

    output, status = scan(app, baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(1), output
    expect(output).to include("UNAPPROVED  URLWithCredentials  #{ShippedSecrets.digest(url)}  demo.app/demo")
    expect(output).not_to include(ShippedSecretsFixtures::FAKE_HEX_KEY)
  end

  it 'detects URL user information with an empty path and ignores an email address in a query' do
    app = File.join(dir, 'demo.app')
    url = "https://#{ShippedSecretsFixtures::FAKE_HEX_KEY}@errors.example.com"
    write(app, 'endpoints.txt', [url, 'https://example.com?contact=help@example.org/tickets',
                                 'https://example.com/contact/@support', 'https://bad host@example.com/invalid'].join("\n"))

    output, status = scan(app, baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(1), output
    expect(output).to include("URLWithCredentials  #{ShippedSecrets.digest(url)}  demo.app/endpoints.txt",
                              '0 approved finding(s), 1 not in the baseline.')
    expect(output).not_to include(ShippedSecretsFixtures::FAKE_HEX_KEY)
  end

  it 'honors an existing URI baseline for a basic-auth URL' do
    app = File.join(dir, 'demo.app')
    url = "https://operator:#{ShippedSecretsFixtures::FAKE_HEX_KEY}@errors.example.com/reports"
    write(app, 'endpoint.txt', "#{url}?team=ios#daily")
    baseline = write(dir, 'baseline.yml', [{ 'detector' => 'URI', 'digest' => ShippedSecrets.digest(url),
                                             'reason' => 'Synthetic fixture.' }].to_yaml)

    output, status = scan(app, baseline: baseline)

    expect(status.exitstatus).to eq(0), output
    expect(output).to include("URI  #{ShippedSecrets.digest(url)}  demo.app/endpoint.txt",
                              '1 approved finding(s), 0 not in the baseline.')
    expect(output).not_to include(ShippedSecretsFixtures::FAKE_HEX_KEY)
  end

  it 'passes when the token digest is uppercase in the baseline' do
    baseline = write(dir, 'baseline.yml', <<~YAML)
      - detector: ZendeskShapedToken
        digest: "#{token_digest.upcase}"
        reason: Test fixture.
    YAML

    output, status = scan(fake_archive(dir), baseline: baseline)

    expect(status.exitstatus).to eq(0), output
    expect(output).to include('1 approved finding(s), 0 not in the baseline.')
  end

  it 'ignores a token outside Products' do
    archive = fake_archive(dir, binary_path: 'dSYMs/demo.app.dSYM/Contents/Resources/DWARF/demo')

    output, status = scan(archive, baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(0), output
  end

  it 'fails on a token in an .ipa' do
    output, status = scan(fake_ipa(dir), baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(1), output
    expect(output).to include("UNAPPROVED  ZendeskShapedToken  #{token_digest}  demo.app/demo")
  end

  it 'fails on a token in a built .app, without printing it' do
    output, status = scan(fake_app(dir, 'demo.app'), baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(1), output
    expect(output).to include("UNAPPROVED  ZendeskShapedToken  #{token_digest}  demo.app/demo")
    expect(output).not_to include(ShippedSecretsFixtures::FAKE_TOKEN)
  end

  it 'reports the same finding however the .app path is spelled' do
    fake_app(dir, 'demo.app')
    baseline = empty_baseline(dir)

    ['./demo.app', 'demo.app/'].each do |input|
      output, status = scan(input, baseline: baseline, chdir: dir)

      expect(status.exitstatus).to eq(1), output
      expect(output).to include('1 not in the baseline')
      expect(output).to match(%r{  demo\.app/demo$})
    end
  end

  it 'shows the selected directory for every input, including renamed and repeated archives' do
    File.rename(fake_archive(dir), File.join(dir, 'archive.ipa'))
    File.rename(fake_ipa(dir), File.join(dir, 'export.zip'))
    fake_app(dir, 'Demo App.app')
    output, status = scan('archive.ipa', 'export.zip', 'Demo App.app', 'archive.ipa', baseline: empty_baseline(dir), chdir: dir)

    expect(status.exitstatus).to eq(1), output
    expect(output).to include(<<~LOG)
      --- :lock: Scanning for shipped credentials
        "archive.ipa" → "demo.xcarchive/Products/"
        "export.zip" → "Payload/"
        "Demo App.app" → App bundle
        "archive.ipa" → "demo.xcarchive/Products/"
      0 approved finding(s), 4 not in the baseline.
    LOG
  end

  it 'scans every input' do
    clean = File.join(dir, 'clean.app')
    write(clean, 'Info.plist', '<plist/>')
    write(clean, 'empty-resource', '')

    output, status = scan(clean, fake_app(dir, 'clip.app'), baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(1), output
    expect(output).to include('clip.app/clip')
  end

  it 'finds Mach-O strings in a bundle whose name includes brackets' do
    output, status = scan(fake_app(dir, 'Demo [QA].app'), baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(1), output
    expect(output).to include('Demo [QA].app/Demo [QA]')
  end

  it 'finds a credential in a resource file' do
    app = File.join(dir, 'demo.app')
    write(app, 'config.json', JSON.generate(zendesk: ShippedSecretsFixtures::FAKE_TOKEN))
    output, status = scan(app, baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(1), output
    expect(output).to include("ZendeskShapedToken  #{token_digest}  demo.app/config.json")
  end

  it 'scans ordinary resources through a top-level app symlink' do
    app = File.join(dir, 'original.app')
    write(app, 'config.json', JSON.generate(zendesk: ShippedSecretsFixtures::FAKE_TOKEN))
    link = File.join(dir, 'Release.app')
    File.symlink(app, link)

    output, status = scan(link, baseline: empty_baseline(dir))
    expect(status.exitstatus).to eq(1), output
    expect(output).to include("ZendeskShapedToken  #{token_digest}  Release.app/config.json")
  end

  it 'uses the canonical shipped root for resources under a linked Products directory' do
    bundle = File.join(dir, 'Demo.xcarchive')
    write(bundle, 'Build/demo.app/config.json', JSON.generate(zendesk: ShippedSecretsFixtures::FAKE_TOKEN))
    File.symlink('Build', File.join(bundle, 'Products'))
    root = ShippedSecrets.archive_root(dir, 'demo.xcarchive.zip')

    findings = Dir.mktmpdir { |work| ShippedSecrets.scan_tree(root, work, trufflehog: 'trufflehog') }
    expect(findings.map(&:to_s)).to eq(["ZendeskShapedToken  #{token_digest}  demo.app/config.json"])
  end

  it 'requires baseline approval for an annotated resource detected by a built-in detector' do
    key = "AIzaSy#{Digest::SHA256.hexdigest('synthetic Firebase fixture')[0, 33]}"
    digest = ShippedSecrets.digest(key)
    app = File.join(dir, 'demo.app')
    write(app, 'config.js', "const firebaseApiKey = '#{key}'; // trufflehog:ignore\n")
    baseline = empty_baseline(dir)

    output, status = scan(app, baseline: baseline)
    expect(status.exitstatus).to eq(1), output
    expect(output).to include("UNAPPROVED  GoogleGeminiAPIKey  #{digest}  demo.app/config.js")
    expect(output).not_to include(key)

    File.write(baseline, [{ 'detector' => 'GoogleGeminiAPIKey', 'digest' => digest, 'reason' => 'Fixture.' }].to_yaml)
    output, status = scan(app, baseline: baseline)
    expect(status.exitstatus).to eq(0), output
    expect(output).to include('1 approved finding(s), 0 not in the baseline.')
  end

  %w[UTF-16LE UTF-16BE].each do |encoding|
    it "finds a credential in a #{encoding} Mach-O string" do
      app = File.join(dir, 'demo.app')
      value = "zendesk\0\u2603 #{ShippedSecretsFixtures::FAKE_TOKEN} \u2603".encode(encoding).b
      write(app, 'demo', ShippedSecretsFixtures::MACH_O_HEADER + value)

      output, status = scan(app, baseline: empty_baseline(dir))
      expect(status.exitstatus).to eq(1), output
      expect(output).to include("ZendeskShapedToken  #{token_digest}  demo.app/demo")
    end
  end

  it 'finds an exact-length UTF-16LE credential after a NUL-terminated ASCII string' do
    app = File.join(dir, 'demo.app')
    write(app, 'demo', "#{ShippedSecretsFixtures::MACH_O_HEADER}zendesk\0foo\0#{ShippedSecretsFixtures::FAKE_TOKEN.encode('UTF-16LE').b}")
    output, status = scan(app, baseline: empty_baseline(dir))

    expect(status.exitstatus).to eq(1), output
    expect(output).to include("ZendeskShapedToken  #{token_digest}  demo.app/demo")
  end

  it 'scans decoded binary plist strings and reports the original path' do
    app = File.join(dir, 'demo.app')
    values = { 'nested' => [{ 'zendesk' => ShippedSecretsFixtures::FAKE_TOKEN, 'next' => 'more' }] }
    script = 'import json, plistlib, sys; sys.stdout.buffer.write(plistlib.dumps(json.load(sys.stdin), fmt=plistlib.FMT_BINARY, sort_keys=False))'
    data, status = Open3.capture2('python3', '-I', '-c', script, stdin_data: JSON.generate(values), binmode: true)
    expect(status).to be_success
    # The next object's printable type marker touches the credential in the raw bytes.
    expect(data).to include("#{ShippedSecretsFixtures::FAKE_TOKEN}Tmore")
    write(app, 'Settings.plist', data)

    output, status = scan(app, baseline: empty_baseline(dir))
    expect(status.exitstatus).to eq(1), output
    expect(output).to include("ZendeskShapedToken  #{token_digest}  demo.app/Settings.plist")
    expect(output).not_to include(ShippedSecretsFixtures::FAKE_TOKEN)
  end

  it 'keeps the plist key as context for a NUL-terminated credential in opaque data' do
    app = File.join(dir, 'demo.app')
    script = <<~PYTHON
      import plistlib, sys
      value = bytes([255]) + sys.stdin.buffer.read() + bytes([0])
      values = {"first": value, "padding": "x" * 32768, "zendesk": value}
      sys.stdout.buffer.write(plistlib.dumps(values, fmt=plistlib.FMT_BINARY, sort_keys=False))
    PYTHON
    data, status = Open3.capture2('python3', '-I', '-c', script, stdin_data: ShippedSecretsFixtures::FAKE_TOKEN, binmode: true)
    expect(status).to be_success
    write(app, 'Settings.plist', data)
    output, status = scan(app, baseline: empty_baseline(dir))
    expect(status.exitstatus).to eq(1), output
    expect(output).to include("ZendeskShapedToken  #{token_digest}  demo.app/Settings.plist")
  end

  it 'retains the detector key for a shared plist array and dictionary while terminating cycles' do
    app = File.join(dir, 'demo.app')
    write_plist_fixture(app, 'shared', value: ShippedSecretsFixtures::FAKE_TOKEN)

    output, status = scan(app, baseline: empty_baseline(dir))
    expect(status.exitstatus).to eq(1), output
    expect(output).to include("ZendeskShapedToken  #{token_digest}  demo.app/Shared.plist")
    expect(output).not_to include(ShippedSecretsFixtures::FAKE_TOKEN)
  end

  it 'finds an approved credential inside gzip-compressed plist data' do
    key = "sk_live_#{Digest::SHA256.hexdigest('synthetic compressed Stripe fixture')[0, 24]}"
    digest = ShippedSecrets.digest(key)
    app = File.join(dir, 'demo.app')
    write_plist_fixture(app, 'gzip', value: key)
    dumps = File.join(dir, 'dumps')
    Dir.mkdir(dumps)
    sources = ShippedSecrets.prepare_dumps(app, dumps)
    expect(File.read(sources.keys.find { |path| File.basename(path) == 'strings.txt' })).not_to include('sk_live_')
    baseline = write(dir, 'baseline.yml', [{ 'detector' => 'Stripe', 'digest' => digest, 'reason' => 'Fixture.' }].to_yaml)

    output, status = scan(app, baseline: baseline)
    expect(status.exitstatus).to eq(0), output
    expect(output).to include('1 approved finding(s), 0 not in the baseline.', "Stripe  #{digest}  demo.app/Shared.plist")
    expect(output).not_to include(key)
  end

  %w[string data nested].each do |kind|
    it "counts one approved Stripe finding in plist #{kind} values with adjacent objects" do
      key = "sk_live_#{Digest::SHA256.hexdigest('synthetic Stripe fixture')[0, 24]}"
      script = <<~PYTHON
        import plistlib, sys
        values = [sys.stdin.read(), "more"]
        if sys.argv[1] == "data":
            values = [bytes([255]) + values[0].encode(), b"more"]
        encoded = plistlib.dumps(values, fmt=plistlib.FMT_BINARY)
        if sys.argv[1] == "nested":
            encoded = plistlib.dumps({"embedded": encoded}, fmt=plistlib.FMT_BINARY)
        sys.stdout.buffer.write(encoded)
      PYTHON
      data, status = Open3.capture2('python3', '-I', '-c', script, kind, stdin_data: key, binmode: true)
      expect(status).to be_success
      expect(data).to include(key + (kind == 'data' ? 'Dmore' : 'Tmore'))
      app = File.join(dir, 'demo.app')
      write(app, 'Settings.plist', data)
      digest = ShippedSecrets.digest(key)
      baseline = write(dir, 'baseline.yml', [{ 'detector' => 'Stripe', 'digest' => digest, 'reason' => 'Fixture.' }].to_yaml)

      output, status = scan(app, baseline: baseline)
      expect(status.exitstatus).to eq(0), output
      expect(output).to include('1 approved finding(s), 0 not in the baseline.', "Stripe  #{digest}  demo.app/Settings.plist")
      expect(output).not_to include(key)
    end
  end
end

context 'scan_shipped_secrets on Android' do
  include ShippedSecretsFixtures
  include AndroidFixture

  let(:dir) { Dir.mktmpdir }
  after { FileUtils.remove_entry(dir) }

  def scan_with_stub_aapt2(package, command = 'exit 1')
    aapt2 = write(dir, 'aapt2', "#!/bin/sh\necho raw-resource-content >&2\n#{command}\n")
    File.chmod(0o755, aapt2)
    env = { 'PATH' => "#{dir}:#{ENV.fetch('PATH')}", 'ANDROID_HOME' => nil, 'ANDROID_SDK_ROOT' => nil }
    Open3.capture2e(env, ShippedSecretsFixtures::BIN, '--trufflehog', 'trufflehog', '--baseline', empty_baseline(dir), package)
  end

  it 'chooses the newest stable SDK build-tools ahead of the tool on PATH' do
    %w[9.0.0 10.0.0 11.0.0-rc1].each do |version|
      tool = write(dir, "build-tools/#{version}/aapt2", "#!/bin/sh\n")
      File.chmod(0o755, tool)
    end
    fallback = write(dir, 'bin/aapt2', "#!/bin/sh\n")
    File.chmod(0o755, fallback)
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:fetch).with('ANDROID_HOME', nil).and_return(dir)
    allow(ENV).to receive(:fetch).with('PATH').and_return(File.dirname(fallback))

    expect(ShippedSecrets.find_aapt2).to eq(File.join(dir, 'build-tools/10.0.0/aapt2'))
  end

  it 'rejects a zip renamed to look like an Android package' do
    %w[apk aab].each do |ext|
      package = write_zip(File.join(dir, "bad.#{ext}"), { 'other' => 'content' })
      output, status = scan(package, baseline: empty_baseline(dir))
      expect(status.exitstatus).to eq(2), output
      expect(output).to include('Missing Android package manifest')
    end
  end

  it 'requires a file for the manifest, even when a directory has the expected name' do
    package = write_zip(File.join(dir, 'bad.apk'), { 'AndroidManifest.xml/' => '', 'assets/text' => 'content' })
    output, status = scan(package, baseline: empty_baseline(dir))
    expect(status.exitstatus).to eq(2), output
    expect(output).to include('Missing Android package manifest')
  end

  it 'rejects a control character at the end of a manifest name' do
    package = write_zip(File.join(dir, 'bad.apk'), { "AndroidManifest.xml\r" => 'data' })
    output, status = scan_with_stub_aapt2(package)
    expect(status.exitstatus).to eq(2), output
    # Some Info-ZIP builds render the carriage return as ^M, leaving no matching manifest.
    expect(output).to match(/Invalid Android package entry path|Missing Android package manifest/)
  end

  it 'rejects duplicate entries before scanning' do
    package = write_zip(File.join(dir, 'duplicate.apk'), [%w[AndroidManifest.xml one], %w[AndroidManifest.xml two]])
    output, status = scan(package, baseline: empty_baseline(dir))
    expect(status.exitstatus).to eq(2), output
    expect(output).to include('Duplicate Android package entry')
  end

  it 'reports an unsupported DEX version without exposing its contents' do
    package = write_zip(File.join(dir, 'future.apk'), { 'AndroidManifest.xml' => '', 'classes.dex' => "dex\n041\0private-data" })
    output, status = scan_with_stub_aapt2(package)
    expect(status.exitstatus).to eq(2), output
    expect(output).to include('classes.dex', 'Unsupported DEX version')
    expect(output).not_to include('private-data')
  end

  it 'rejects invalid DEX lengths, missing terminators and overlapping strings' do
    data = fixture_dex(ShippedSecretsFixtures::FAKE_TOKEN)
    first = data.unpack1('x112V')
    malformed = [
      data.dup.tap { |bytes| bytes.setbyte(first, 119) },
      data.dup.tap { |bytes| bytes.setbyte(-1, 120) },
      data.dup.tap { |bytes| bytes[116, 4] = [first + 1].pack('V') }
    ]
    malformed.each do |bytes|
      package = write_zip(File.join(dir, 'bad.apk'), { 'AndroidManifest.xml' => '', 'classes.dex' => bytes })
      output, status = scan_with_stub_aapt2(package)
      expect(status.exitstatus).to eq(2), output
      expect(output).to include('classes.dex', 'Invalid DEX string')
      expect(output).not_to include(ShippedSecretsFixtures::FAKE_TOKEN)
    end
  end

  it 'keeps ordinary assets whose first four bytes resemble DEX or binary XML' do
    entries = { 'AndroidManifest.xml' => 'manifest', 'assets/words.txt' => "dex\nordinary\n",
                'assets/data.bin' => "\x03\x00\x08\x00ordinary", 'assets/short.bin' => "\x03\0\x08\0",
                'assets/small.bin' => [3, 8, 7].pack('vvV') }
    package = write_zip(File.join(dir, 'assets.apk'), entries)
    allow(ShippedSecrets).to receive(:find_aapt2).and_return('/bin/echo')
    root = File.join(dir, 'payload')
    Dir.mkdir(root)
    paths = ShippedSecrets::AndroidPackage.new(package, root).prepare.invert
    entries.keys.grep(%r{\Aassets/}).each do |name|
      file = paths.fetch(name)
      expect(File.binread(file)).to eq(entries.fetch(name))
      expect(ShippedSecrets.binary_format(file, android: true)).to be_nil
    end
  end

  it 'fails closed on an encrypted APK entry' do
    write(dir, 'AndroidManifest.xml', 'private-data')
    system('zip', '-q', '-P', 'public-test-fixture', 'locked.apk', 'AndroidManifest.xml', chdir: dir, exception: true)
    output, status = scan_with_stub_aapt2(File.join(dir, 'locked.apk'))
    expect(status.exitstatus).to eq(2), output
    expect(output).to include('Invalid ZIP entry contents')
    expect(output).not_to include('private-data')
  end

  it 'attributes equal-sized entries in central-directory order and skips store-only bundle metadata' do
    entries = {
      'BundleConfig.pb' => '', '-x' => 'metadata', 'a\\b' => 'root metadata', 'base/a[1]*.pb' => 'module descriptor',
      'base/manifest/AndroidManifest.xml' => 'manifest',
      'base/assets/one' => 'alpha', 'BUNDLE-METADATA/tool/build.txt' => 'unused',
      'META-INF/signatures/info' => 'metadata', 'base/assets/two' => 'bravo'
    }
    package = write_zip(File.join(dir, 'ordered.aab'), entries, reverse_directory: true)
    File.binwrite(package, File.binread(package).sub('unused', 'broken'))
    allow(ShippedSecrets).to receive(:find_aapt2).and_return('/bin/echo')

    root = File.join(dir, 'payload')
    Dir.mkdir(root)
    paths = ShippedSecrets::AndroidPackage.new(package, root).prepare.invert
    expect(paths.keys).to contain_exactly('base/manifest/AndroidManifest.xml', 'base/assets/one', 'base/assets/two')
    expect(File.binread(paths.fetch('base/assets/one'))).to eq('alpha')
    expect(File.binread(paths.fetch('base/assets/two'))).to eq('bravo')
  end

  it 'rejects an entry with a bad checksum before decoding it' do
    package = write_zip(File.join(dir, 'corrupt.apk'), { 'AndroidManifest.xml' => 'original' })
    File.binwrite(package, File.binread(package).sub('original', 'modified'))
    output, status = scan_with_stub_aapt2(package)
    expect(status.exitstatus).to eq(2), output
    expect(output).to include('Invalid ZIP entry contents')
    expect(output).not_to include('modified')
  end

  it 'rejects a data entry marked as a Unix directory' do
    package = write_zip(File.join(dir, 'bad.apk'), { 'classes.dex' => 'data', 'AndroidManifest.xml' => '' })
    bytes = File.binread(package)
    central = bytes.index("PK\x01\x02".b)
    bytes.setbyte(central + 5, 3) # Unix creator, with directory mode in the external attributes.
    bytes[central + 38, 4] = [0o040755 << 16].pack('V')
    File.binwrite(package, bytes)

    output, status = scan_with_stub_aapt2(package)
    expect(status.exitstatus).to eq(2), output
    expect(output).to include('Invalid Android package directory')
  end

  it 'rejects a longer local name even when its prefix matches the central directory' do
    package = write_zip(File.join(dir, 'bad.apk'), { 'AndroidManifest.xml' => 'data' })
    bytes = File.binread(package)
    bytes[26, 2] = ['AndroidManifest.xml'.bytesize + 1].pack('v')
    File.binwrite(package, bytes)

    output, status = scan_with_stub_aapt2(package)
    expect(status.exitstatus).to eq(2), output
    expect(output).to include('Invalid ZIP entry contents', 'AndroidManifest.xml')
  end

  it 'reports the shipped path when a compiled resource cannot be decoded, keeping tool diagnostics private' do
    package = write_zip(File.join(dir, 'bad.apk'), { 'AndroidManifest.xml' => 'raw-resource-content' })
    output, status = scan_with_stub_aapt2(package)
    expect(status.exitstatus).to eq(2), output
    expect(output).to include('AndroidManifest.xml')
    expect(output).not_to include('raw-resource-content')
  end

  it 'fails closed when the XML tree succeeds but the string pool is incomplete' do
    package = write_zip(File.join(dir, 'bad.apk'), { 'AndroidManifest.xml' => 'manifest' })
    output, status = scan_with_stub_aapt2(package, <<~SH)
      if [ "$2" = xmlstrings ]; then
        echo 'String pool of 2 unique UTF-8 non-sorted strings, 2 entries and 0 styles using 64 bytes:'
        echo 'String #0 : private-pool-value'
      fi
    SH
    expect(status.exitstatus).to eq(2), output
    expect(output).to include('aapt2 dump xmlstrings failed', 'AndroidManifest.xml')
    expect(output).not_to include('private-pool-value', 'raw-resource-content')
  end

  it 'rejects ambiguous pool indices when a multiline value looks like the next string' do
    package = write_zip(File.join(dir, 'bad.apk'), { 'AndroidManifest.xml' => 'manifest' })
    output, status = scan_with_stub_aapt2(package, <<~SH)
      if [ "$2" = xmlstrings ]; then
        echo 'String pool of 2 unique UTF-8 non-sorted strings, 2 entries and 0 styles using 64 bytes:'
        echo 'String #0 : first'
        echo 'String #1 : continuation'
        echo 'String #1 : #{ShippedSecretsFixtures::FAKE_HEX_KEY}'
      fi
    SH
    expect(status.exitstatus).to eq(2), output
    expect(output).to include('Ambiguous aapt2 string pool', 'AndroidManifest.xml')
    expect(output).not_to include(ShippedSecretsFixtures::FAKE_HEX_KEY)
  end

  it 'identifies the package and shipped module when an Android plist fails to decode' do
    entries = { 'BundleConfig.pb' => '', 'base/manifest/AndroidManifest.xml' => 'manifest',
                'feature/manifest/AndroidManifest.xml' => 'manifest',
                'base/assets/Settings.plist' => '<plist><string>ok</string></plist>',
                'feature/assets/Settings.plist' => 'bplist00private-data' }
    package = write_zip(File.join(dir, 'app.aab'), entries)
    output, status = scan_with_stub_aapt2(package, <<~SH)
      if [ "$2" = xmlstrings ]; then
        for file in "$@"; do
          case "$file" in
            *.zip) echo 'String pool of 0 unique UTF-8 non-sorted strings, 0 entries and 0 styles using 28 bytes:' ;;
          esac
        done
      fi
    SH
    expect(status.exitstatus).to eq(2), output
    expect(output).to include('app.aab', 'Could not decode binary plist', 'feature/assets/Settings.plist')
    expect(output).not_to include('base/assets/Settings.plist', 'private-data', 'shipped-secrets')
  end

  it 'requires APK XML declared by the resource table to decode even if its header is damaged' do
    entries = { 'AndroidManifest.xml' => 'manifest', 'resources.arsc' => 'table', 'res/a.xml' => 'damaged' }
    package = write_zip(File.join(dir, 'damaged.apk'), entries)
    output, status = scan_with_stub_aapt2(package, <<~SH)
      case "$2" in
        resources) echo '      () (file) res/a.xml type=XML' ;;
        strings) echo 'String pool of 0 unique UTF-8 non-sorted strings, 0 entries and 0 styles using 28 bytes:' ;;
        xmltree) unzip -p "$5" AndroidManifest.xml | grep -q '^manifest$' || exit 1 ;;
      esac
    SH
    expect(status.exitstatus).to eq(2), output
    expect(output).to include('aapt2 dump xmltree failed', 'res/a.xml')
  end

  it 'scans padded binary XML even when the APK resource table does not identify it' do
    skip 'trufflehog is not installed' unless trufflehog_available?
    aapt2 = ShippedSecrets.find_aapt2
    skip 'aapt2 is not installed' unless aapt2 || ENV['ANDROID_SCANNER_REQUIRED']
    expect(aapt2).not_to be_nil

    compiled = compile_resources(dir, ShippedSecretsFixtures::FAKE_TOKEN, aapt2, false)
    xml = File.binread(File.join(compiled, 'res/xml/test.xml'))
    entries = { 'AndroidManifest.xml' => File.binread(File.join(compiled, 'AndroidManifest.xml')),
                'assets/config.xml' => "#{xml}\0", 'r/a.xml' => "#{xml}\0\0\0\0" }
    package = write_zip(File.join(dir, 'padded.apk'), entries)
    output, status = scan(package, baseline: empty_baseline(dir))
    expect(status.exitstatus).to eq(1), output
    digest = ShippedSecrets.digest(AndroidFixture::RESOURCE_KEY)
    expect(output).to include("BareHexKey  #{digest}  assets/config.xml", "BareHexKey  #{digest}  r/a.xml")
    expect(output).not_to include(AndroidFixture::RESOURCE_KEY)
  end

  it 'reports the same findings before and after aligning and signing a compressed APK' do
    skip 'trufflehog is not installed' unless trufflehog_available?
    aapt2 = ShippedSecrets.find_aapt2
    skip 'aapt2 is not installed' unless aapt2

    tools = File.dirname(aapt2)
    skip 'full Android Build Tools are not installed' unless %w[zipalign apksigner].all? { |tool| File.executable?(File.join(tools, tool)) }
    skip 'keytool is not installed' unless system('keytool', '-help', out: File::NULL, err: File::NULL)

    compile_resources(dir, ShippedSecretsFixtures::FAKE_TOKEN, aapt2, false)
    sign_apk(dir, tools)
    unsigned, signed = %w[unsigned.apk signed.apk].map do |name|
      output, status = scan(File.join(dir, name), baseline: empty_baseline(dir))
      expect(status.exitstatus).to eq(1), output
      output.lines.grep(/^  UNAPPROVED /)
    end
    expect(unsigned.join).to include("BareHexKey  #{ShippedSecrets.digest(AndroidFixture::RESOURCE_KEY)}  resources.arsc")
    expect(signed).to match_array(unsigned)
  end

  it 'groups identical internal paths by APK and keeps path approvals relative to each APK' do
    skip 'trufflehog is not installed' unless trufflehog_available?
    aapt2 = ShippedSecrets.find_aapt2
    skip 'aapt2 is not installed' unless aapt2 || ENV['ANDROID_SCANNER_REQUIRED']
    expect(aapt2).not_to be_nil

    compiled = compile_resources(dir, ShippedSecretsFixtures::FAKE_TOKEN, aapt2, false)
    manifest = File.binread(File.join(compiled, 'AndroidManifest.xml'))
    keys = %w[first second].map { |name| Digest::SHA256.hexdigest(name) }
    packages = keys.each_with_index.map do |key, index|
      write_zip(File.join(dir, "app #{index}.apk"), { 'AndroidManifest.xml' => manifest, 'assets/config.txt' => key })
    end
    rule = { 'detector' => 'BareHexKey', 'path' => 'AndroidManifest.xml', 'reason' => 'Fixture.' }
    output, status = scan(*packages, baseline: write(dir, 'approved.yml', [rule].to_yaml))
    expect(status.exitstatus).to eq(1), output
    expect(output).to include('2 approved finding(s), 4 not in the baseline.')
    reports = output.split('Findings for ').drop(1)
    expect(reports.size).to eq(packages.size)
    packages.each_with_index do |package, index|
      expect(reports[index]).to start_with(package.inspect)
      expect(reports[index]).to include('1 BareHexKey finding(s) by path AndroidManifest.xml',
                                        "UNAPPROVED  BareHexKey  #{ShippedSecrets.digest(keys[index])}  assets/config.txt",
                                        'UNAPPROVED  URLWithCredentials')
    end
  end

  %w[apk aab].each do |ext|
    it "finds credentials in DEX, resources, XML, assets and native code in an #{ext.upcase}" do
      skip 'trufflehog is not installed' unless trufflehog_available?
      aapt2 = ShippedSecrets.find_aapt2
      skip 'aapt2 is not installed' unless aapt2 || ENV['ANDROID_SCANNER_REQUIRED']
      expect(aapt2).not_to be_nil

      package = android_package(dir, ext, ShippedSecretsFixtures::FAKE_TOKEN, aapt2)

      digest = ShippedSecrets.digest(ShippedSecretsFixtures::FAKE_TOKEN)
      prefix = ext == 'aab' ? 'feature/' : ''
      paths = ['assets/settings.txt', 'assets/Settings.txt', 'assets/Été[1].txt', 'assets/Grün.txt', 'assets/token?[prod]*.txt', 'lib/arm64-v8a/libdemo.so',
               ext == 'aab' ? 'resources.pb' : 'resources.arsc']
      paths << '-x' if ext == 'apk'
      dex = ext == 'aab' ? 'feature/dex/classes2.dex' : 'classes2.dex'
      stripe_digest = ShippedSecrets.digest("sk_live_#{ShippedSecretsFixtures::FAKE_TOKEN[0, 24]}")
      hex_digest = ShippedSecrets.digest(ShippedSecretsFixtures::FAKE_HEX_KEY)
      output, status = scan(package, baseline: empty_baseline(dir))
      expect(status.exitstatus).to eq(1), output
      expect(output).to include("#{package.inspect} → #{(ext == 'aab' ? 'Bundle modules' : 'APK contents').inspect}")
      paths.each { |path| expect(output).to include("ZendeskShapedToken  #{digest}  #{prefix}#{path}") }
      expect(output).to include("Stripe  #{stripe_digest}  #{dex}", "BareHexKey  #{hex_digest}  #{dex}")
      expect(output).not_to include("ZendeskShapedToken  #{digest}  #{dex}")
      xml_path = output[/^  UNAPPROVED  ZendeskShapedToken  #{digest}  (.+\.xml)$/, 1]
      expect(xml_path).to match(ext == 'aab' ? %r{\Afeature/res/[^/]+\.xml\z} : %r{\Ares/xml/test\.xml\z})
      expect(output).not_to include(ShippedSecretsFixtures::FAKE_TOKEN, AndroidFixture::RESOURCE_KEY, 'BUNDLE-METADATA', 'tokenXpanything.txt')

      resources = if ext == 'aab'
                    ['base/manifest/AndroidManifest.xml', 'feature/manifest/AndroidManifest.xml', 'feature/resources.pb', xml_path]
                  else
                    ['AndroidManifest.xml', 'resources.arsc', xml_path]
                  end
      standalone = [['BareHexKey', ShippedSecrets.digest(AndroidFixture::RESOURCE_KEY)], ['URLWithCredentials', ShippedSecrets.digest(AndroidFixture::RESOURCE_URL)]]
      standalone.each do |detector, hash|
        expect(output.scan(/^  UNAPPROVED  #{detector}  #{hash}  (.+)$/).flatten).to match_array(resources)
      end

      entries = (standalone + [['ZendeskShapedToken', digest], ['Stripe', stripe_digest]]).map do |detector, approved_digest|
        { 'detector' => detector, 'digest' => approved_digest, 'reason' => 'Synthetic fixture.' }
      end
      entries << { 'detector' => 'BareHexKey', 'path' => dex, 'reason' => 'Synthetic DEX fixture.' }
      baseline = write(dir, 'approved.yml', entries.to_yaml)
      output, status = scan(package, baseline: baseline)
      expect(status.exitstatus).to eq(0), output
      count = paths.size + 3 + (resources.size * standalone.size)
      expect(output).to include("#{count} approved finding(s), 0 not in the baseline.", "1 BareHexKey finding(s) by path #{dex}")
    end
  end
end
