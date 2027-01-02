# frozen_string_literal: true

require 'tmpdir'
require 'webmock/rspec'

module BrewResources
  # Methods defined in brew-resources.rb
end

RSpec.describe(BrewResources) do
  describe '#fetch_gem' do
    let(:spec)      { instance_double(Gem::Specification, full_name: 'nokogiri-1.15.2') }
    let(:gem_url)   { 'https://rubygems.org/gems/nokogiri-1.15.2.gem'                   }
    let(:gem_bytes) { "fake gem bytes\n"                                                }

    context 'with a 200 response' do
      before { stub_request(:get, gem_url).to_return(status: 200, body: gem_bytes) }

      it 'returns the gem bytes' do
        expect(fetch_gem(spec)).to(eq(gem_bytes))
      end
    end

    context 'with a 500 response' do
      before { stub_request(:get, gem_url).to_return(status: 500, body: 'service unavailable') }

      it 'raises with the status code, URL, and body excerpt' do
        expect { fetch_gem(spec) }
          .to(raise_error(RuntimeError, /500.*#{Regexp.escape(gem_url)}.*service unavailable/))
      end
    end

    context 'with a 404 response' do
      before { stub_request(:get, gem_url).to_return(status: 404, body: '<html>Not Found</html>') }

      it 'raises with the status code' do
        expect { fetch_gem(spec) }
          .to(raise_error(RuntimeError, /HTTP 404/))
      end
    end
  end

  describe '#required_ruby_version' do
    let(:gemspec) do
      Gem::Specification.new('native', '1.0.0') do |s|
        s.summary = 'native'
        s.authors = ['Test']
        s.files = []
        s.required_ruby_version = ['>= 3.3', '< 4.1.dev']
      end
    end

    let(:gem_body) do
      Dir.mktmpdir do |dir|
        path = File.join(dir, 'native.gem')
        Gem::DefaultUserInteraction.use_ui(Gem::SilentUI.new) { Gem::Package.build(gemspec, true, false, path) }
        File.binread(path)
      end
    end

    it 'reads the constraint from the packaged gem' do
      expect(required_ruby_version(gem_body)).to(eq(Gem::Requirement.new('>= 3.3', '< 4.1.dev')))
    end
  end

  describe '#homebrew_target' do
    [
      ['arm64-darwin', %w[on_macos on_arm]],
      ['x86_64-darwin', %w[on_macos on_intel]],
      ['aarch64-linux-gnu', %w[on_linux on_arm]],
      ['x86_64-linux', %w[on_linux on_intel]],
      ['x86_64-linux-musl', nil],
      ['x64-mingw-ucrt', nil],
      ['java', nil]
    ].each do |platform, target|
      it "maps #{platform} to #{target.inspect}" do
        expect(homebrew_target(Gem::Platform.new(platform))).to(eq(target))
      end
    end
  end

  describe '#select_builds' do
    let(:source) { build('ruby') }
    let(:native) { %w[arm64-darwin x86_64-darwin aarch64-linux-gnu x86_64-linux-gnu].map { |p| build(p) } }

    before do
      allow(self).to(receive(:required_ruby_version).and_return(Gem::Requirement.new('>= 3.3', '< 4.1.dev')))
      allow(self).to(receive(:required_ruby_version).with('ruby').and_return(Gem::Requirement.new('>= 2.7')))
    end

    def build(name)
      platform = name == 'ruby' ? name : Gem::Platform.new(name)
      { spec: instance_double(Gem::Specification, name: 'prism', full_name: "prism-2.3.0-#{name}", platform: platform), body: name }
    end

    def select(builds, version)
      select_builds(builds, Gem::Version.new(version))
    end

    it 'returns the source gem when there is no platform gem' do
      expect(select([source], '4.1')).to(eq([source]))
    end

    it 'returns only the platform gems when they cover every target and support the Ruby' do
      expect(select([source, *native], '4.0')).to(eq(native))
    end

    it 'returns only the source gem when the platform gems exclude the Ruby' do
      expect(select([source, *native], '4.1')).to(eq([source]))
    end

    it 'returns only the source gem when a single platform gem excludes the Ruby' do
      allow(self).to(receive(:required_ruby_version).and_return(Gem::Requirement.new('>= 2.7')))
      allow(self).to(receive(:required_ruby_version).with('arm64-darwin').and_return(Gem::Requirement.new('< 4.1.dev')))
      expect(select([source, *native], '4.1')).to(eq([source]))
    end

    it 'returns the source gem when the platform gems miss a target' do
      expect(select([source, native.first], '4.0')).to(eq([source]))
    end

    it 'keeps an incomplete set of platform gems when there is no source gem' do
      expect(select([native.first], '4.0')).to(eq([native.first]))
    end

    it 'ignores platforms Homebrew cannot install' do
      foreign = %w[java x64-mingw-ucrt x86_64-linux-musl].map { |p| build(p) }
      expect(select([*native, *foreign], '4.0')).to(eq(native))
    end

    it 'raises naming the gems when the platform gems exclude the Ruby and there is no source gem' do
      expect { select(native.first(2), '4.1') }
        .to(raise_error(RuntimeError, /cannot vendor prism for Ruby 4\.1.*prism-2\.3\.0-arm64-darwin, prism-2\.3\.0-x86_64-darwin/))
    end

    it 'raises when the source gem excludes the Ruby too' do
      expect { select([source, *native], '2.6') }
        .to(raise_error(RuntimeError, /cannot vendor prism for Ruby 2\.6/))
    end
  end

  describe '#run_brew_resources' do
    # Both paths were relative to the process working directory: the fixture was
    # written into the repository itself and the teardown then `rm -rf`'d
    # 'spec/fixtures' from wherever rspec happened to be running. Dir.mktmpdir
    # keeps the fixture out of the working tree and removes it for us, so nothing
    # deletes a relative path it does not own.
    let(:fixture_dir)   { Dir.mktmpdir                           }
    let(:lockfile_path) { File.join(fixture_dir, 'Gemfile.lock') }
    let(:gemfile_path)  { File.join(fixture_dir, 'Gemfile')      }

    after { FileUtils.remove_entry(fixture_dir) }

    before do
      File.write(gemfile_path, <<~GEMFILE)
        source 'https://rubygems.org'

        gem 'example'

        group :development do
          gem 'devonly'
        end

        group :test do
          gem 'testonly'
        end
      GEMFILE

      File.write(lockfile_path, <<~LOCK)
        GEM
          remote: https://rubygems.org/
          specs:
            devonly (4.5.6)
            example (1.2.3)
            testonly (7.8.9)

        PLATFORMS
          ruby

        DEPENDENCIES
          devonly
          example
          testonly

        BUNDLED WITH
           2.5.0
      LOCK
      allow(self).to(receive_messages(fetch_gem: 'gem bytes', required_ruby_version: Gem::Requirement.default))
    end

    it 'prints a Homebrew resource block for a default-group gem' do
      expect { run_brew_resources(lockfile_path) }
        .to(output(/resource 'example' do/).to_stdout)
    end

    it 'prints the sha256 of the downloaded gem' do
      expect { run_brew_resources(lockfile_path) }
        .to(output(/sha256 '#{Digest::SHA256.hexdigest('gem bytes')}'/).to_stdout)
    end

    context 'when a gem is locked as a source and platform builds' do
      before do
        platforms = %w[aarch64-linux arm64-darwin x86_64-darwin x86_64-linux].map { |platform| "    example (1.2.3-#{platform})\n" }
        File.write(lockfile_path, File.read(lockfile_path).sub("    example (1.2.3)\n") { |line| line + platforms.join })
        allow(self).to(receive(:required_ruby_version).and_return(Gem::Requirement.new('>= 2.7')))
      end

      it 'prints only the platform resources when they support the Ruby' do
        expect { run_brew_resources(lockfile_path, ruby_version: '4.0') }
          .to(output(/\A  on_linux do\n(?!.*example-1\.2\.3\.gem).*example-1\.2\.3-x86_64-linux\.gem/m).to_stdout)
      end

      it 'prints only the source resource when a platform build excludes the Ruby' do
        allow(self).to(receive(:fetch_gem)) { |spec| spec.platform.to_s }
        allow(self).to(receive(:required_ruby_version).with('arm64-darwin').and_return(Gem::Requirement.new('< 4.1.dev')))

        expect { run_brew_resources(lockfile_path, ruby_version: '4.1') }
          .to(output(/\A  resource 'example' do\n.*example-1\.2\.3\.gem'\n.*\n  end\n\n\z/).to_stdout)
      end
    end

    it 'omits development-group gems' do
      expect { run_brew_resources(lockfile_path) }
        .not_to(output(/resource 'devonly' do/).to_stdout)
    end

    it 'omits test-group gems' do
      expect { run_brew_resources(lockfile_path) }
        .not_to(output(/resource 'testonly' do/).to_stdout)
    end

    it 'never emits bundler, which ships with Ruby' do
      expect { run_brew_resources(lockfile_path) }
        .not_to(output(/resource 'bundler' do/).to_stdout)
    end

    it 'raises a clear error when the Gemfile is missing' do
      FileUtils.rm_f(gemfile_path)
      expect { run_brew_resources(lockfile_path) }
        .to(raise_error(RuntimeError, /needs the Gemfile/))
    end

    it 'writes no fixture into the repository working tree' do
      run_brew_resources(lockfile_path)
      expect(Dir.exist?(File.join(__dir__, 'fixtures'))).to(be(false))
    end
  end

  describe '#format_resource' do
    context 'with ruby platform' do
      let(:spec)   { instance_double(Gem::Specification, name: 'nokogiri', full_name: 'nokogiri-1.15.2', platform: 'ruby') }
      let(:sha256) { 'abc123def456'                                                                                        }
      let(:lines)  { format_resource(spec, sha256)                                                                         }

      it 'returns resource block lines', :aggregate_failures do
        expect(lines).to(include("  resource 'nokogiri' do"))
        expect(lines).to(include("    url 'https://rubygems.org/gems/nokogiri-1.15.2.gem'"))
        expect(lines).to(include("    sha256 'abc123def456'"))
        expect(lines).to(include('  end'))
      end

      it 'does not include platform-specific wrapping', :aggregate_failures do
        expect(lines.join("\n")).not_to(include('on_macos'))
        expect(lines.join("\n")).not_to(include('on_linux'))
      end

      it 'ends with an empty string for spacing' do
        expect(lines.last).to(eq(''))
      end
    end

    context 'with darwin arm64 platform' do
      let(:platform) { Gem::Platform.new('arm64-darwin') }
      let(:spec)   { instance_double(Gem::Specification, name: 'nokogiri', full_name: 'nokogiri-1.15.2-arm64-darwin', platform: platform) }
      let(:sha256) { 'xyz789'                                                                                                             }
      let(:lines)  { format_resource(spec, sha256)                                                                                        }

      it 'wraps in on_macos and on_arm blocks', :aggregate_failures do
        expect(lines).to(include('  on_macos do', '    on_arm do'))
        expect(lines).to(include("      resource 'nokogiri' do"))
        expect(lines).to(include("        url 'https://rubygems.org/gems/nokogiri-1.15.2-arm64-darwin.gem'"))
        expect(lines).to(include("        sha256 'xyz789'", '      end', '    end', '  end'))
      end
    end

    context 'with darwin x86_64 platform' do
      let(:platform) { Gem::Platform.new('x86_64-darwin') }
      let(:spec)   { instance_double(Gem::Specification, name: 'nokogiri', full_name: 'nokogiri-1.15.2-x86_64-darwin', platform: platform) }
      let(:sha256) { 'intel123'                                                                                                            }
      let(:lines)  { format_resource(spec, sha256)                                                                                         }

      it 'wraps in on_macos and on_intel blocks', :aggregate_failures do
        expect(lines).to(include('  on_macos do', '    on_intel do'))
        expect(lines).to(include("      resource 'nokogiri' do"))
      end
    end

    context 'with linux platform' do
      let(:platform) { Gem::Platform.new('x86_64-linux') }
      let(:spec)   { instance_double(Gem::Specification, name: 'nokogiri', full_name: 'nokogiri-1.15.2-x86_64-linux', platform: platform) }
      let(:sha256) { 'linux123'                                                                                                           }
      let(:lines)  { format_resource(spec, sha256)                                                                                        }

      it 'wraps in on_linux and on_intel blocks', :aggregate_failures do
        expect(lines).to(include('  on_linux do', '    on_intel do'))
      end
    end

    context 'with linux arm64 platform' do
      let(:platform) { Gem::Platform.new('aarch64-linux') }
      let(:spec)   { instance_double(Gem::Specification, name: 'nokogiri', full_name: 'nokogiri-1.15.2-aarch64-linux', platform: platform) }
      let(:sha256) { 'linuxarm123'                                                                                                         }
      let(:lines)  { format_resource(spec, sha256)                                                                                         }

      it 'wraps in on_linux and on_arm blocks', :aggregate_failures do
        expect(lines).to(include('  on_linux do', '    on_arm do'))
      end
    end
  end
end
