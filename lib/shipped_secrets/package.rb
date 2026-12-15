# frozen_string_literal: true

require 'open3'
require 'tmpdir'

# Expand macOS installers for scanning.
module ShippedSecrets
  PKGUTIL = '/usr/sbin/pkgutil'

  module_function

  # Scans every component an installer would install, not only its apps.
  def scan_package(pkg, trufflehog:)
    raise ArgumentError, "Scanning #{pkg} needs macOS's #{PKGUTIL}" unless File.executable?(PKGUTIL)

    Dir.mktmpdir('shipped-secrets') do |work|
      expanded = File.join(work, 'package')
      _, output, status = Open3.capture3(PKGUTIL, '--expand-full', File.absolute_path(pkg), expanded)
      raise "pkgutil could not expand #{pkg.inspect}: #{output.strip}" unless status.success?

      apps = Dir.glob('**/*.app', base: expanded)
      raise ArgumentError, "Expected an app inside #{pkg}" unless apps.any? { |path| File.lstat(File.join(expanded, path)).directory? }

      scan_tree(File.realpath(expanded), work, trufflehog: trufflehog)
    end
  end
end
