# frozen_string_literal: true

require 'digest'

# Build a small APK or AAB with actual AAPT2-compiled resources.
module AndroidFixture
  RESOURCE_KEY = Digest::SHA256.hexdigest('synthetic Android resource')[0, 32]
  RESOURCE_URL = "https://#{RESOURCE_KEY}@errors.example.com/42".freeze

  def android_package(dir, extension, token, aapt2)
    bundle = extension == 'aab'
    prefix = bundle ? 'feature/' : ''
    compiled = compile_resources(dir, token, aapt2, bundle)
    entries = compiled_entries(compiled, prefix, bundle)
    entries[prefix + (bundle ? 'dex/classes2.dex' : 'classes2.dex')] = fixture_dex(token)
    entries["#{prefix}lib/arm64-v8a/libdemo.so"] = "\x7fELF\0zendesk\0".b + token.encode('UTF-16LE').b
    %w[settings.txt Settings.txt Été[1].txt].each { |name| entries[prefix + "assets/#{name}"] = "zendesk #{token}" }
    entries["#{prefix}assets/Grün.txt".encode('IBM437').b] = "zendesk #{token}"
    entries["#{prefix}assets/token?[prod]*.txt"] = "zendesk #{token}"
    entries["#{prefix}assets/tokenXpanything.txt"] = 'ordinary resource'
    entries['-x'] = "zendesk #{token}" unless bundle
    if bundle
      entries['BundleConfig.pb'] = ''
      entries['BUNDLE-METADATA/build.txt'] = "zendesk #{token}"
    end
    write_zip(File.join(dir, "demo.#{extension}"), entries)
  end

  def compile_resources(dir, token, aapt2, bundle)
    attributes = %(value="#{RESOURCE_KEY}" endpoint="#{RESOURCE_URL}")
    manifest = write(dir, 'AndroidManifest.xml', %(<manifest package="org.example.scanner"><application #{attributes}/></manifest>))
    write(dir, 'res/values/test.xml', <<~XML)
      <resources>
        <string name="zendesk_token">#{token}</string>
        <string name="value">#{RESOURCE_KEY}</string>
        <string name="endpoint">#{RESOURCE_URL}</string>
        <string name="multiline">first\\nsecond</string>
      </resources>
    XML
    # A second XML in the same batch must not inherit the findings from test.xml.
    write(dir, 'res/xml/other.xml', '<config/>')
    write(dir, 'res/xml/test.xml', %(<config zendesk="#{token}" #{attributes}/>))
    system(aapt2, 'compile', '--dir', 'res', '-o', 'compiled.zip', chdir: dir, exception: true)
    flags = bundle ? ['--proto-format'] : []
    system(aapt2, 'link', *flags, '--manifest', manifest, '-o', 'resources.zip', 'compiled.zip', chdir: dir, exception: true)
    system(aapt2, 'optimize', '--shorten-resource-paths', '-o', 'shortened.zip', 'resources.zip', chdir: dir, exception: true) if bundle

    compiled = File.join(dir, 'linked')
    system('unzip', '-q', bundle ? 'shortened.zip' : 'resources.zip', '-d', compiled, chdir: dir, exception: true)
    compiled
  end

  def compiled_entries(compiled, prefix, bundle)
    Dir.glob('**/*', base: compiled).each_with_object({}) do |name, entries|
      file = File.join(compiled, name)
      next unless File.file?(file)

      data = File.binread(file)
      if bundle && name == 'AndroidManifest.xml'
        name = "manifest/#{name}"
        entries["base/#{name}"] = data
      end
      entries[prefix + name] = data
    end
  end

  # Keep AAPT2's compression choices and use a disposable key for the APK signing block.
  def sign_apk(dir, tools)
    File.rename(File.join(dir, 'resources.zip'), File.join(dir, 'unsigned.apk'))
    system(File.join(tools, 'zipalign'), '4', 'unsigned.apk', 'aligned.apk', chdir: dir, exception: true)
    system('keytool', '-genkeypair', '-storetype', 'PKCS12', '-keystore', 'test.p12', '-storepass', 'fixture', '-alias', 'test',
           '-keyalg', 'RSA', '-dname', 'CN=Scan fixture', '-validity', '1', chdir: dir, exception: true)
    signer = File.join(tools, 'apksigner')
    system(signer, 'sign', '--ks', 'test.p12', '--ks-pass', 'pass:fixture', '--min-sdk-version', '24',
           '--v1-signing-enabled', 'false', '--out', 'signed.apk', 'aligned.apk', chdir: dir, exception: true)
    system(signer, 'verify', '--min-sdk-version', '24', 'signed.apk', chdir: dir, exception: true)
  end

  def fixture_dex(token)
    # Separate the detector keyword from its value by more than one scanner chunk, as in a sorted DEX pool.
    strings = [ShippedSecretsFixtures::FAKE_HEX_KEY, token, "sk_live_#{token[0, 24]}#{' ' * 16}", 't' * 32_768, 'zendesk', '日本語'].sort
    data = "\0".b * (112 + (4 * strings.size))
    data[0, 8] = "dex\n039\0"
    data[56, 8] = [strings.size, 112].pack('V2')
    strings.each_with_index do |value, index|
      data[112 + (4 * index), 4] = [data.bytesize].pack('V')
      # These fixture strings contain only BMP characters, one UTF-16 unit each.
      length = value.length
      while length >= 128
        data << ((length & 127) | 128)
        length >>= 7
      end
      data << length << value.b << "\0"
    end
    data[32, 12] = [data.bytesize, 112, 0x12345678].pack('V3')
    data
  end
end
