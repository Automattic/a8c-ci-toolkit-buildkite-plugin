# frozen_string_literal: true

require 'yaml'

# The findings an app approves to ship, listed in its baseline file.
module ShippedSecrets
  Baseline = Struct.new(:digests, :path_rules, keyword_init: true)
  PathRule = Struct.new(:detector, :path, :except, keyword_init: true) do
    def approves?(finding)
      finding.detector == detector &&
        File.fnmatch?(path, finding.path, File::FNM_PATHNAME | File::FNM_EXTGLOB) &&
        !except.include?(finding.digest)
    end
  end

  DIGEST_PATTERN = /\A\h{16}\z/

  module_function

  def load_baseline(path)
    entries = YAML.safe_load_file(path)
    entries = [] if entries.nil?
    raise ArgumentError, "Expected a list of baseline entries in #{path}" unless entries.is_a?(Array)

    baseline = Baseline.new(digests: Set.new, path_rules: [])
    entries.each_with_index do |entry, index|
      rule = baseline_rule(entry, "Baseline entry #{index + 1} in #{path}")
      rule.is_a?(PathRule) ? baseline.path_rules << rule : baseline.digests << rule
    end
    baseline
  rescue Psych::Exception
    raise ArgumentError, "Invalid YAML in baseline #{path}"
  end

  def validate_baseline_fields(entry, location)
    raise ArgumentError, "#{location} must be a mapping" unless entry.is_a?(Hash)

    allowed = %w[detector reason digest path except]
    raise ArgumentError, "#{location} contains an unknown field. Allowed fields are #{allowed.join(', ')}" unless (entry.keys - allowed).empty?

    missing = %w[detector reason].select { |key| entry[key].to_s.strip.empty? }
    raise ArgumentError, "#{location} is missing #{missing.join(', ')}" unless missing.empty?
    raise ArgumentError, "#{location} needs either a digest or a path, not both" unless entry.key?('digest') ^ entry.key?('path')
  end

  # An entry approves either one value anywhere (`digest`) or every finding of its detector in matching files (`path`).
  def baseline_rule(entry, location)
    validate_baseline_fields(entry, location)
    return path_rule(entry, location) if entry.key?('path')

    raise ArgumentError, "#{location}: except only applies to a path entry" if entry.key?('except')

    [entry['detector'], valid_digest(entry['digest'], location)]
  end

  def path_rule(entry, location)
    path = entry['path']
    raise ArgumentError, "#{location}: path must be a non-empty string" unless path.is_a?(String) && !path.strip.empty?

    except = entry.fetch('except', [])
    raise ArgumentError, "#{location}: except must be a list of digests" unless except.is_a?(Array)

    PathRule.new(detector: entry['detector'], path: path, except: except.to_set { |digest| valid_digest(digest, location) })
  end

  def valid_digest(digest, location)
    return digest.downcase if digest.is_a?(String) && digest.match?(DIGEST_PATTERN)

    raise ArgumentError, "#{location}: digest must be 16 hex characters, quoted if all digits"
  end

  # Returns :digest, the approving PathRule, or nil. A digest entry approves a value even where a path rule excludes it.
  def approving_rule(finding, baseline)
    return :digest if baseline.digests.include?([finding.detector, finding.digest])

    baseline.path_rules.find { |rule| rule.approves?(finding) }
  end

  def approved?(finding, baseline)
    !approving_rule(finding, baseline).nil?
  end
end
