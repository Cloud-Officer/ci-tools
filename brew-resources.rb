#!/usr/bin/env ruby

# frozen_string_literal: true

require 'bundler'
require 'digest'
require 'httparty'
require 'rubygems/package'
require 'stringio'
require_relative 'lib/cli_main'

# macOS and Linux, each on Intel and ARM.
HOMEBREW_TARGET_COUNT = 4

def fetch_gem(spec)
  url = "https://rubygems.org/gems/#{spec.full_name}.gem"
  response = HTTParty.get(url)
  raise("rubygems.org returned HTTP #{response.code} for #{url}: #{response.message} — #{response.body.to_s[0, 200]}") unless response.code == 200

  response.body
end

# The lockfile does not record required_ruby_version, so it is read from the gem itself.
def required_ruby_version(gem_body)
  Gem::Package.new(StringIO.new(gem_body)).spec.required_ruby_version
end

def homebrew_target(platform)
  return if platform == 'ruby' || platform.version == 'musl'

  os =
    case platform.os
    when 'darwin' then 'on_macos'
    when 'linux' then 'on_linux'
    end

  cpu =
    case platform.cpu
    when 'x86_64' then 'on_intel'
    when 'arm64', 'aarch64' then 'on_arm'
    end

  [os, cpu] if os && cpu
end

# Homebrew keeps only the first resource of a given name, so a gem ships as its source build or its platform builds, never both.
def select_builds(builds, ruby_version)
  sources, others = builds.partition { |build| build[:spec].platform == 'ruby' }
  platforms = others.select { |build| homebrew_target(build[:spec].platform) }
  targets = platforms.map { |build| homebrew_target(build[:spec].platform) }
  candidates = platforms.any? && (sources.empty? || targets.uniq.size == HOMEBREW_TARGET_COUNT) ? [platforms, sources] : [sources]
  selected = candidates.find { |group| group.any? && group.all? { |build| required_ruby_version(build[:body]).satisfied_by?(ruby_version) } }
  return selected if selected

  names = builds.map { |build| build[:spec].full_name }
  raise("cannot vendor #{builds.first[:spec].name} for Ruby #{ruby_version}: no usable set of builds among #{names.join(', ')}")
end

def format_resource(spec, sha256)
  lines = []

  if spec.platform == 'ruby'
    lines << "  resource '#{spec.name}' do"
    lines << "    url 'https://rubygems.org/gems/#{spec.full_name}.gem'"
    lines << "    sha256 '#{sha256}'"
  else
    os, cpu = homebrew_target(spec.platform)

    lines << "  #{os} do"
    lines << "    #{cpu} do"
    lines << "      resource '#{spec.name}' do"
    lines << "        url 'https://rubygems.org/gems/#{spec.full_name}.gem'"
    lines << "        sha256 '#{sha256}'"
    lines << '      end'
    lines << '    end'
  end

  lines << '  end'
  lines << ''
  lines
end

def default_group_dependencies(gemfile_path, lockfile_path)
  Bundler::Definition
    .build(gemfile_path, lockfile_path, false)
    .dependencies
    .filter_map { |dependency| dependency.name if dependency.groups.include?(:default) }
end

def runtime_specs(lockfile_path)
  gemfile_path = File.join(File.dirname(lockfile_path), 'Gemfile')

  raise("#{gemfile_path} not found: resolving the runtime closure needs the Gemfile, not just the lockfile") unless File.exist?(gemfile_path)

  specs_by_name = Bundler::LockfileParser.new(Bundler.read_file(lockfile_path)).specs.group_by(&:name)
  queue = default_group_dependencies(gemfile_path, lockfile_path)
  reached = {}

  until queue.empty?
    name = queue.shift
    next if reached.key?(name) || !specs_by_name.key?(name)

    reached[name] = specs_by_name[name]
    specs_by_name[name].each { |spec| queue.concat(spec.dependencies.map(&:name)) }
  end

  # bundler appears in the lockfile graph but ships with Ruby, so it is never vendored.
  reached.except('bundler').values.flatten
end

def run_brew_resources(lockfile_path = 'Gemfile.lock', ruby_version: RUBY_VERSION)
  target = Gem::Version.new(ruby_version)

  runtime_specs(lockfile_path).group_by(&:name).each_value do |specs|
    builds = specs.map { |spec| { spec: spec, body: fetch_gem(spec) } }

    select_builds(builds, target).each do |build|
      format_resource(build[:spec], Digest::SHA256.hexdigest(build[:body])).each { |line| puts(line) }
    end
  end
end

# :nocov:
if __FILE__ == $PROGRAM_NAME
  CliMain.run! do
    options =
      CliMain.parse_options!(mandatory: []) do |opts|
        opts.on('--ruby-version version', String, 'Ruby the gems must support, such as 4.1 (default: the running Ruby)')
      end

    run_brew_resources(ruby_version: options.fetch(:'ruby-version', RUBY_VERSION))
  end
end
# :nocov:
