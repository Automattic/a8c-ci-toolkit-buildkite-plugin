#!/usr/bin/env ruby
# frozen_string_literal: true

# Exit codes: 0 nothing new, 1 unapproved findings, 2 the scan could not run.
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

def scan_input(input, trufflehog)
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

inputs = 'ARCHIVE.xcarchive.zip|APP.ipa|APP.app|INSTALLER.pkg|APP.apk|APP.aab'
options = {}

parser = OptionParser.new do |opts|
  opts.banner = "Usage: scan_shipped_secrets --baseline PATH [--trufflehog PATH] #{inputs}..."
  opts.on('--baseline PATH', 'The findings approved to ship') { |value| options[:baseline] = value }
  opts.on('--trufflehog PATH', 'TruffleHog executable') { |value| options[:trufflehog] = value }
end

begin
  parser.parse!
  raise OptionParser::MissingArgument, '--baseline' unless options[:baseline]
  raise OptionParser::MissingArgument, inputs if ARGV.empty?

  baseline = ShippedSecrets.load_baseline(options[:baseline])
  ARGV.each { |input| ShippedSecrets.validate_input(input) }
  $stdout.sync = true
  reports = with_trufflehog(options[:trufflehog]) do |trufflehog|
    puts '--- :lock: Scanning for shipped credentials'
    ARGV.map do |input|
      findings = scan_input(input, trufflehog)
      [input, findings.group_by { |finding| ShippedSecrets.approving_rule(finding, baseline) }]
    end
  end
rescue StandardError => e
  warn "scan_shipped_secrets: #{e.message}"
  exit 2
end

total = reports.sum { |_, by_rule| by_rule.values.sum(&:size) }
unapproved = reports.sum { |_, by_rule| by_rule.fetch(nil, []).size }

puts "#{total - unapproved} approved finding(s), #{unapproved} not in the baseline."
reports.each do |input, by_rule|
  puts "Findings for #{input.inspect}" if reports.size > 1
  by_rule.fetch(:digest, []).each { |finding| puts "  approved    #{finding}" }
  # A path rule can approve hundreds of findings, so report it by count.
  baseline.path_rules.each do |rule|
    puts "  approved    #{by_rule.fetch(rule, []).size} #{rule.detector} finding(s) by path #{rule.path}"
  end
  by_rule.fetch(nil, []).each { |finding| puts "  UNAPPROVED  #{finding}" }
end

if unapproved.positive?
  puts <<~HINT

    Each unapproved finding is a credential-shaped value in what ships to users.
    If it is meant to ship, check what it grants and add its detector, digest and a reason to #{options[:baseline]}.
    Otherwise, keep it out of the build.
  HINT
  exit 1
end
