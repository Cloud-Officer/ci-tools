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

  describe '#select_builds' do
    let(:source) { { spec: instance_double(Gem::Specification, name: 'prism', full_name: 'prism-2.3.0', platform: 'ruby'), body: 'source' } }
    let(:mac)    { platform_build('arm64-darwin')                                                                                           }
    let(:linux)  { platform_build('x86_64-linux-gnu')                                                                                       }

    before do
      allow(self).to(receive(:required_ruby_version).and_return(Gem::Requirement.new('>= 3.3', '< 4.1.dev')))
    end

    def platform_build(platform)
      { spec: instance_double(Gem::Specification, name: 'prism', full_name: "prism-2.3.0-#{platform}", platform: Gem::Platform.new(platform)), body: platform }
    end

    it 'returns the source gem when there is no platform gem' do
      expect(select_builds([source], Gem::Version.new('4.1'))).to(eq([source]))
    end

    it 'returns only the platform gems when they all support the Ruby' do
      expect(select_builds([source, mac, linux], Gem::Version.new('4.0'))).to(eq([mac, linux]))
    end

    it 'returns only the source gem when the platform gems exclude the Ruby' do
      expect(select_builds([source, mac, linux], Gem::Version.new('4.1'))).to(eq([source]))
    end

    it 'returns only the source gem when a single platform gem excludes the Ruby' do
      allow(self).to(receive(:required_ruby_version).with('arm64-darwin').and_return(Gem::Requirement.new('>= 3.3')))
      expect(select_builds([source, mac, linux], Gem::Version.new('4.1'))).to(eq([source]))
    end

    it 'raises naming the gems when they exclude the Ruby and there is no source gem' do
      expect { select_builds([mac, linux], Gem::Version.new('4.1')) }
        .to(raise_error(RuntimeError, /no build of prism supports Ruby 4\.1: prism-2\.3\.0-arm64-darwin, prism-2\.3\.0-x86_64-linux-gnu/))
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
      allow(self).to(receive(:fetch_gem).and_return('gem bytes'))
    end

    it 'prints a Homebrew resource block for a default-group gem' do
      expect { run_brew_resources(lockfile_path) }
        .to(output(/resource 'example' do/).to_stdout)
    end

    it 'prints the sha256 of the downloaded gem' do
      expect { run_brew_resources(lockfile_path) }
        .to(output(/sha256 '#{Digest::SHA256.hexdigest('gem bytes')}'/).to_stdout)
    end

    context 'when a gem is locked as a source and a platform build' do
      before do
        File.write(lockfile_path, File.read(lockfile_path).sub("    example (1.2.3)\n", "    example (1.2.3)\n    example (1.2.3-arm64-darwin)\n"))
        allow(self).to(receive(:required_ruby_version).and_return(Gem::Requirement.new('< 4.1.dev')))
      end

      it 'prints one source resource for a Ruby the platform build excludes' do
        expect { run_brew_resources(lockfile_path, ruby_version: '4.1') }
          .to(output(/\A  resource 'example' do\n.*example-1\.2\.3\.gem'\n.*\n  end\n\n\z/).to_stdout)
      end

      it 'prints only the platform resource for a Ruby it supports' do
        expect { run_brew_resources(lockfile_path, ruby_version: '4.0') }
          .to(output(/\A  on_macos do\n(?!.*example-1\.2\.3\.gem).*example-1\.2\.3-arm64-darwin\.gem/m).to_stdout)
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
      let(:platform) { instance_double(Gem::Platform, os: 'darwin', cpu: 'arm64') }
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
      let(:platform) { instance_double(Gem::Platform, os: 'darwin', cpu: 'x86_64') }
      let(:spec)   { instance_double(Gem::Specification, name: 'nokogiri', full_name: 'nokogiri-1.15.2-x86_64-darwin', platform: platform) }
      let(:sha256) { 'intel123'                                                                                                            }
      let(:lines)  { format_resource(spec, sha256)                                                                                         }

      it 'wraps in on_macos and on_intel blocks', :aggregate_failures do
        expect(lines).to(include('  on_macos do', '    on_intel do'))
        expect(lines).to(include("      resource 'nokogiri' do"))
      end
    end

    context 'with linux platform' do
      let(:platform) { instance_double(Gem::Platform, os: 'linux', cpu: 'x86_64') }
      let(:spec)   { instance_double(Gem::Specification, name: 'nokogiri', full_name: 'nokogiri-1.15.2-x86_64-linux', platform: platform) }
      let(:sha256) { 'linux123'                                                                                                           }
      let(:lines)  { format_resource(spec, sha256)                                                                                        }

      it 'wraps in on_linux and on_intel blocks', :aggregate_failures do
        expect(lines).to(include('  on_linux do', '    on_intel do'))
      end
    end

    context 'with linux arm64 platform' do
      let(:platform) { instance_double(Gem::Platform, os: 'linux', cpu: 'aarch64') }
      let(:spec)   { instance_double(Gem::Specification, name: 'nokogiri', full_name: 'nokogiri-1.15.2-aarch64-linux', platform: platform) }
      let(:sha256) { 'linuxarm123'                                                                                                         }
      let(:lines)  { format_resource(spec, sha256)                                                                                         }

      it 'wraps in on_linux and on_arm blocks', :aggregate_failures do
        expect(lines).to(include('  on_linux do', '    on_arm do'))
      end
    end
  end
end
