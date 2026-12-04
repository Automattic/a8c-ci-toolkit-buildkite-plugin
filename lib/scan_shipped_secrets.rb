#!/usr/bin/env ruby
# frozen_string_literal: true

#
# Usage:
#   scan_shipped_secrets --baseline PATH [--trufflehog PATH] ARCHIVE.xcarchive.zip|APP.ipa|APP.app...
#
# Exit codes: 0 nothing new, 1 unapproved findings, 2 the scan could not run.
#
require 'optparse'
require_relative 'shipped_secrets/baseline'
require_relative 'shipped_secrets/scanner'

options = { trufflehog: 'trufflehog' }

parser = OptionParser.new do |opts|
  opts.banner = 'Usage: scan_shipped_secrets --baseline PATH [--trufflehog PATH] ARCHIVE.xcarchive.zip|APP.ipa|APP.app...'
  opts.on('--baseline PATH', 'The findings approved to ship') { |value| options[:baseline] = value }
  opts.on('--trufflehog PATH', 'TruffleHog executable') { |value| options[:trufflehog] = value }
end

begin
  parser.parse!
  raise OptionParser::MissingArgument, '--baseline' unless options[:baseline]
  raise OptionParser::MissingArgument, 'ARCHIVE.xcarchive.zip|APP.ipa|APP.app' if ARGV.empty?

  baseline = ShippedSecrets.load_baseline(options[:baseline])
  findings = ARGV.flat_map do |input|
    if File.directory?(input)
      ShippedSecrets.scan_app(input, trufflehog: options[:trufflehog])
    else
      ShippedSecrets.scan_archive(input, trufflehog: options[:trufflehog])
    end
  end
rescue StandardError => e
  warn "scan_shipped_secrets: #{e.message}"
  exit 2
end

approved, unapproved = findings.partition { |finding| ShippedSecrets.approved?(finding, baseline) }

puts "#{approved.size} approved finding(s), #{unapproved.size} not in the baseline."
approved.each { |finding| puts "  approved    #{finding}" }
unapproved.each { |finding| puts "  UNAPPROVED  #{finding}" }

if unapproved.any?
  puts <<~HINT

    Each unapproved finding is a credential-shaped value in what ships to users.
    If it is meant to ship, check what it grants and add its detector, digest and a reason to #{options[:baseline]}.
    Otherwise, keep it out of the build.
  HINT
  exit 1
end
