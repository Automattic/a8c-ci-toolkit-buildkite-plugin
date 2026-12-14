.DEFAULT_GOAL := default

RUBY_VERSION := $(shell cat .ruby-version)

default: lint test
lint: buildkite-plugin-lint rubocop shellcheck
test: buildkite-plugin-test rspec

docker_run := docker run -t --rm -v "${PWD}"/:/plugin -w /plugin
rspec_setup := apt-get update -qq && apt-get install -y --no-install-recommends zip && gem install --silent rspec -v 3.13.0

buildkite-plugin-lint:
	@echo ~~~ 🕵️ Plugin Linter
	$(docker_run) buildkite/plugin-linter --id automattic/a8c-ci-toolkit

shellcheck:
	@echo ~~~ 🕵️ ShellCheck
	$(docker_run) koalaman/shellcheck $(shell find hooks bin -type f -not -name "*.ps1") --exclude=SC1071

rubocop:
	@echo ~~~ 🕵️ Rubocop
	$(docker_run) ruby:$(RUBY_VERSION) /bin/bash -c \
	  "bundle install && bundle exec rubocop"

buildkite-plugin-test:
	@echo ~~~ 🔬 Plugin Tester
	$(docker_run) buildkite/plugin-tester

rspec:
	@echo ~~~ 🔬 Rspec
	$(docker_run) ruby:$(RUBY_VERSION) /bin/bash -c \
	  "$(rspec_setup) && rspec tests/*.rb"

rspec-scan-shipped-secrets:
	@echo ~~~ 🔬 Rspec for scan_shipped_secrets, with TruffleHog
	$(docker_run) ruby:$(RUBY_VERSION) /bin/bash -c \
	  "$(rspec_setup) && bin/install_trufflehog_binary --install-dir /usr/local/bin && TRUFFLEHOG_REQUIRED=1 rspec tests/test_scan_shipped_secrets.rb"
