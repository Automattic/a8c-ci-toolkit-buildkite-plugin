#!/usr/bin/env ruby
# frozen_string_literal: true

#
# Usage:
#   scan_shipped_secrets --baseline PATH [--trufflehog PATH] ARCHIVE.xcarchive.zip|APP.ipa|APP.app|INSTALLER.pkg|APP.apk|APP.aab...
#
# Exit codes: 0 nothing new, 1 unapproved findings, 2 the scan could not run.
#
require 'optparse'
require_relative 'shipped_secrets/baseline'
require_relative 'shipped_secrets/scanner'

def with_trufflehog(executable)
  return yield executable if executable

  Dir.mktmpdir('trufflehog') do |dir|
    installer = File.expand_path('../bin/install_trufflehog_binary', __dir__)
    installed = system({ 'PATH' => "#{dir}:#{ENV.fetch('PATH')}" }, installer, '--install-dir', dir)
    raise 'Could not install TruffleHog' unless installed

    yield File.join(dir, 'trufflehog')
  end
end

options = {}

parser = OptionParser.new do |opts|
  opts.banner = 'Usage: scan_shipped_secrets --baseline PATH [--trufflehog PATH] ARCHIVE.xcarchive.zip|APP.ipa|APP.app|INSTALLER.pkg|APP.apk|APP.aab...'
  opts.on('--baseline PATH', 'The findings approved to ship') { |value| options[:baseline] = value }
  opts.on('--trufflehog PATH', 'TruffleHog executable') { |value| options[:trufflehog] = value }
end

begin
  parser.parse!
  raise OptionParser::MissingArgument, '--baseline' unless options[:baseline]
  raise OptionParser::MissingArgument, 'ARCHIVE.xcarchive.zip|APP.ipa|APP.app|INSTALLER.pkg|APP.apk|APP.aab' if ARGV.empty?

  baseline = ShippedSecrets.load_baseline(options[:baseline])
  ARGV.each { |input| ShippedSecrets.validate_input(input) }
  $stdout.sync = true
  findings = with_trufflehog(options[:trufflehog]) do |trufflehog|
    puts '--- :lock: Scanning for shipped credentials'
    ARGV.flat_map do |input|
      if File.directory?(input)
        puts "  #{input.inspect} → App bundle"
        ShippedSecrets.scan_app(input, trufflehog: trufflehog)
      elsif File.extname(input).casecmp?('.pkg')
        puts "  #{input.inspect} → Expanded installer"
        ShippedSecrets.scan_package(input, trufflehog: trufflehog)
      else
        ShippedSecrets.scan_archive(input, trufflehog: trufflehog) do |root|
          puts "  #{input.inspect} → #{root.inspect}"
        end
      end
    end
  end
rescue StandardError => e
  warn "scan_shipped_secrets: #{e.message}"
  exit 2
end

by_rule = findings.group_by { |finding| ShippedSecrets.approving_rule(finding, baseline) }
unapproved = by_rule.fetch(nil, [])
approved_count = findings.size - unapproved.size

puts "#{approved_count} approved finding(s), #{unapproved.size} not in the baseline."
by_rule.fetch(:digest, []).each { |finding| puts "  approved    #{finding}" }
# A path rule can approve hundreds of findings, so report it by count.
baseline.path_rules.each do |rule|
  puts "  approved    #{by_rule.fetch(rule, []).size} #{rule.detector} finding(s) by path #{rule.path}"
end
unapproved.each { |finding| puts "  UNAPPROVED  #{finding}" }

if unapproved.any?
  puts <<~HINT

    Each unapproved finding is a credential-shaped value in what ships to users.
    If it is meant to ship, check what it grants and add its detector, digest and a reason to #{options[:baseline]}.
    Otherwise, keep it out of the build.
  HINT
  exit 1
end
