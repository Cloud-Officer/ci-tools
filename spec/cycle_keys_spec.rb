# frozen_string_literal: true

module CycleKeys
  # Methods defined in cycle-keys.rb
end

RSpec.describe(CycleKeys) do
  describe '#cleanup_secondary_keys' do
    let(:iam)            { Aws::IAM::Client.new(stub_responses: true) }
    let(:primary_key_id) { 'AKIAIOSFODNN7EXAMPLE'                     }

    before do
      allow(iam).to(receive(:update_access_key).and_call_original)
      allow(iam).to(receive(:delete_access_key).and_call_original)
    end

    context 'with active secondary key' do
      let(:metadata) do
        [
          instance_double(Aws::IAM::Types::AccessKeyMetadata, access_key_id: primary_key_id, user_name: 'testuser', status: 'Active'),
          instance_double(Aws::IAM::Types::AccessKeyMetadata, access_key_id: 'AKIAI44QH8DHBSECONDARY', user_name: 'testuser', status: 'Active')
        ]
      end

      before { cleanup_secondary_keys(iam, primary_key_id, metadata) }

      it 'disables and deletes the key', :aggregate_failures do
        expect(iam).to(have_received(:update_access_key).with(hash_including(access_key_id: 'AKIAI44QH8DHBSECONDARY', status: 'Inactive')))
        expect(iam).to(have_received(:delete_access_key).with(hash_including(access_key_id: 'AKIAI44QH8DHBSECONDARY')))
      end
    end

    context 'with inactive secondary key' do
      let(:metadata) do
        [
          instance_double(Aws::IAM::Types::AccessKeyMetadata, access_key_id: primary_key_id, user_name: 'testuser', status: 'Active'),
          instance_double(Aws::IAM::Types::AccessKeyMetadata, access_key_id: 'AKIAI44QH8DHBSECONDARY', user_name: 'testuser', status: 'Inactive')
        ]
      end

      before { cleanup_secondary_keys(iam, primary_key_id, metadata) }

      it 'deletes without disabling', :aggregate_failures do
        expect(iam).not_to(have_received(:update_access_key))
        expect(iam).to(have_received(:delete_access_key).with(hash_including(access_key_id: 'AKIAI44QH8DHBSECONDARY')))
      end
    end

    context 'with only primary key' do
      let(:metadata) do
        [instance_double(Aws::IAM::Types::AccessKeyMetadata, access_key_id: primary_key_id, user_name: 'testuser', status: 'Active')]
      end

      before { cleanup_secondary_keys(iam, primary_key_id, metadata) }

      it 'skips the primary key', :aggregate_failures do
        expect(iam).not_to(have_received(:update_access_key))
        expect(iam).not_to(have_received(:delete_access_key))
      end
    end

    context 'with empty metadata' do
      before { cleanup_secondary_keys(iam, primary_key_id, []) }

      it 'does nothing', :aggregate_failures do
        expect(iam).not_to(have_received(:update_access_key))
        expect(iam).not_to(have_received(:delete_access_key))
      end
    end
  end

  describe '#create_and_save_new_key' do
    let(:iam) { Aws::IAM::Client.new(stub_responses: true) }
    let(:credentials) { instance_double(IniParse::Document) }
    let(:user_name)   { 'testuser'                          }
    let(:lock_file)   { instance_double(File)               }

    before do
      iam.stub_responses(
        :create_access_key,
        { access_key: { access_key_id: 'AKIANEWKEY123', secret_access_key: 'secret123', user_name: user_name, status: 'Active' } }
      )
      allow(credentials).to(receive(:[]).with('test-profile').and_return({}))
      allow(self).to(receive(:save_credentials))
      allow(File).to(receive(:open).with('/tmp/test-credentials.lock', anything, anything).and_yield(lock_file))
      allow(lock_file).to(receive(:flock))
    end

    it 'creates a new access key and returns the key with its secret', :aggregate_failures do
      new_key = create_and_save_new_key(iam, credentials, 'test-profile', user_name, '/tmp/test-credentials')
      expect(new_key.access_key_id).to(eq('AKIANEWKEY123'))
      expect(new_key.secret_access_key).to(eq('secret123'))
    end

    it 'saves without taking its own lock, which the caller already holds' do
      create_and_save_new_key(iam, credentials, 'test-profile', user_name, '/tmp/test-credentials')
      expect(self).to(have_received(:save_credentials).with(credentials))
    end

    it 'does not re-open the lock file, which would deadlock against the held lock' do
      create_and_save_new_key(iam, credentials, 'test-profile', user_name, '/tmp/test-credentials')
      expect(File).not_to(have_received(:open).with('/tmp/test-credentials.lock', anything, anything))
    end

    it 'updates credentials hash with new key', :aggregate_failures do
      cred_hash = {}
      allow(credentials).to(receive(:[]).with('test-profile').and_return(cred_hash))
      create_and_save_new_key(iam, credentials, 'test-profile', user_name, '/tmp/test-credentials')
      expect(cred_hash['aws_access_key_id']).to(eq('AKIANEWKEY123'))
      expect(cred_hash['aws_secret_access_key']).to(eq('secret123'))
    end

    context 'when saving the credentials raises' do
      before do
        allow(self).to(receive(:save_credentials).and_raise(Errno::EACCES.new('permission denied')))
        allow(iam).to(receive(:delete_access_key).and_call_original)
      end

      it 're-raises the disk error after cleanup' do
        expect { create_and_save_new_key(iam, credentials, 'test-profile', user_name, '/tmp/test-credentials') }
          .to(raise_error(Errno::EACCES))
      end

      it 'deletes the orphaned AWS key' do
        begin
          create_and_save_new_key(iam, credentials, 'test-profile', user_name, '/tmp/test-credentials')
        rescue Errno::EACCES
          # expected; we want to inspect side effects after the raise
        end
        expect(iam).to(have_received(:delete_access_key).with(hash_including(access_key_id: 'AKIANEWKEY123', user_name: user_name)))
      end
    end

    context 'when saving the credentials raises and cleanup also fails' do
      before do
        allow(self).to(receive(:save_credentials).and_raise(Errno::EACCES.new('permission denied')))
        allow(iam).to(receive(:delete_access_key).and_raise(Aws::IAM::Errors::ServiceError.new(nil, 'cleanup failed')))
      end

      it 'still re-raises the original disk error' do
        expect { create_and_save_new_key(iam, credentials, 'test-profile', user_name, '/tmp/test-credentials') }
          .to(raise_error(Errno::EACCES))
      end
    end
  end

  describe 'persisting the credentials file' do
    let(:iam)  { Aws::IAM::Client.new(stub_responses: true) }
    let(:dir)  { Dir.mktmpdir                               }
    let(:path) { File.join(dir, 'credentials')              }
    let(:credentials) do
      File.write(path, original)
      File.chmod(0o600, path)
      IniParse.open(path)
    end

    def original
      "[default]\naws_access_key_id = AKIADEFAULT\n\n[dev]\naws_access_key_id = AKIAOLD\naws_secret_access_key = oldsecret"
    end

    def rotate_ignoring(error_class)
      create_and_save_new_key(iam, credentials, 'dev', 'alice', path)
    rescue error_class
      nil
    end

    before do
      iam.stub_responses(:create_access_key, { access_key: { access_key_id: 'AKIANEW', secret_access_key: 'newsecret', user_name: 'alice', status: 'Active' } })
    end

    after { FileUtils.remove_entry(dir) }

    it 'leaves the original file intact when rendering the new content fails partway' do
      allow(credentials).to(receive(:to_ini).and_raise(Errno::ENOSPC))
      rotate_ignoring(Errno::ENOSPC)
      expect(File.read(path)).to(eq(original))
    end

    it 'leaves the original file intact and no temp file behind when the rename fails', :aggregate_failures do
      allow(File).to(receive(:rename).and_raise(Errno::EIO))
      expect { save_credentials(credentials) }
        .to(raise_error(Errno::EIO))
      expect(File.read(path)).to(eq(original))
      expect(Dir.children(dir)).to(eq(['credentials']))
    end

    it 'writes the rotated key and keeps every other profile', :aggregate_failures do
      create_and_save_new_key(iam, credentials, 'dev', 'alice', path)
      saved = IniParse.open(path)
      expect(saved['dev']['aws_access_key_id']).to(eq('AKIANEW'))
      expect(saved['dev']['aws_secret_access_key']).to(eq('newsecret'))
      expect(saved['default']['aws_access_key_id']).to(eq('AKIADEFAULT'))
    end

    it 'replaces the file with one readable only by its owner and leaves no temp file', :aggregate_failures do
      File.chmod(0o644, credentials.path)
      save_credentials(credentials)
      expect(File.stat(path).mode & 0o777).to(eq(0o600))
      expect(Dir.children(dir)).to(eq(['credentials']))
    end

    def contents_at_rename
      renamed = []
      allow(File).to(
        receive(:rename).and_wrap_original do |rename, from, to|
          renamed << File.read(from)
          rename.call(from, to)
        end
      )
      renamed
    end

    it 'has the complete new content on disk before renaming it into place' do
      renamed = contents_at_rename
      save_credentials(credentials)
      expect(renamed).to(eq([credentials.to_ini]))
    end

    context 'when the credentials file is a symlink' do
      let(:link) { File.join(dir, 'link') }

      before do
        File.symlink(path, link)
        credentials.path = link
        credentials['dev']['aws_access_key_id'] = 'AKIALINKED'
      end

      it 'writes through to the target instead of replacing the link', :aggregate_failures do
        save_credentials(credentials)
        expect(File.symlink?(link)).to(be(true))
        expect(IniParse.open(path)['dev']['aws_access_key_id']).to(eq('AKIALINKED'))
      end
    end
  end

  describe '#rollback_key_change' do
    let(:iam)         { Aws::IAM::Client.new(stub_responses: true) }
    let(:credentials) { instance_double(IniParse::Document)        }
    let(:cred_hash)   { {}                                         }
    let(:lock_file)   { instance_double(File)                      }

    def call_rollback
      rollback_key_change(iam, credentials, 'test-profile', 'testuser', 'AKIANEWKEY123', 'AKIAOLDKEY123', 'oldsecret123', 'failed to disable old key')
    end

    before do
      # rollback_key_change builds a cleanup client from the ORIGINAL credentials
      # so the delete does not ride on the key it is deleting.
      allow(Aws::IAM::Client).to(receive(:new).and_return(iam))
      allow(iam).to(receive(:delete_access_key).and_call_original)
      allow(credentials).to(receive(:[]).with('test-profile').and_return(cred_hash))
      allow(self).to(receive(:save_credentials))
      allow(File).to(receive(:open).with('/tmp/test-credentials.lock', anything, anything).and_yield(lock_file))
      allow(lock_file).to(receive(:flock))
    end

    it 'deletes the new key and saves restored credentials', :aggregate_failures do
      call_rollback
      expect(iam).to(have_received(:delete_access_key).with(hash_including(access_key_id: 'AKIANEWKEY123', user_name: 'testuser')))
      expect(self).to(have_received(:save_credentials).with(credentials))
      # The lock is the caller's; re-opening it here would deadlock.
      expect(File).not_to(have_received(:open).with('/tmp/test-credentials.lock', anything, anything))
    end

    it 'restores the original access-key fields in the credentials hash', :aggregate_failures do
      call_rollback
      expect(cred_hash['aws_access_key_id']).to(eq('AKIAOLDKEY123'))
      expect(cred_hash['aws_secret_access_key']).to(eq('oldsecret123'))
    end

    it 're-activates the original key so the restored credentials are usable' do
      allow(iam).to(receive(:update_access_key).and_call_original)
      call_rollback
      expect(iam).to(have_received(:update_access_key).with(hash_including(access_key_id: 'AKIAOLDKEY123', status: 'Active', user_name: 'testuser')))
    end

    it 'still restores credentials when re-activate fails', :aggregate_failures do
      allow(iam).to(receive(:update_access_key).and_raise(Aws::IAM::Errors::ServiceError.new(nil, 'reactivate failed')))
      expect { call_rollback }
        .not_to(raise_error)
      expect(self).to(have_received(:save_credentials).with(credentials))
    end

    it 're-activates the original key before deleting the new one' do
      calls = []
      allow(iam).to(receive(:update_access_key) { calls << :reactivate })
      allow(iam).to(receive(:delete_access_key) { calls << :delete_new })
      call_rollback
      expect(calls).to(eq(%i[reactivate delete_new]))
    end

    it 'builds the cleanup client from the original credentials, not the new key' do
      call_rollback
      expect(Aws::IAM::Client).to(
        have_received(:new).with(hash_including(credentials: an_object_having_attributes(access_key_id: 'AKIAOLDKEY123')))
      )
    end

    it 'swallows errors from delete_access_key without raising' do
      allow(iam).to(receive(:delete_access_key).and_raise(Aws::IAM::Errors::ServiceError.new(nil, 'API error')))
      expect { call_rollback }
        .not_to(raise_error)
    end

    it 'swallows errors from saving the credentials without raising' do
      allow(self).to(receive(:save_credentials).and_raise(Errno::EACCES.new('permission denied')))
      expect { call_rollback }
        .not_to(raise_error)
    end
  end

  describe '#new_key_usable?' do
    let(:iam) { Aws::IAM::Client.new(stub_responses: true) }

    def not_propagated_yet
      Aws::IAM::Errors::InvalidClientTokenId.new(nil, 'not yet valid')
    end

    it 'returns true as soon as the new key authenticates' do
      expect(new_key_usable?(iam, 'AKIANEWKEY123', attempts: 3, delay: 0)).to(be(true))
    end

    it 'retries while the key is not yet propagated, then succeeds' do
      allow(iam).to(receive(:list_access_keys).and_raise(not_propagated_yet).and_return(true))
      expect(new_key_usable?(iam, 'AKIANEWKEY123', attempts: 5, delay: 0)).to(be(true))
    end

    it 'returns false once the attempts are exhausted' do
      allow(iam).to(receive(:list_access_keys).and_raise(not_propagated_yet))
      expect(new_key_usable?(iam, 'AKIANEWKEY123', attempts: 2, delay: 0)).to(be(false))
    end

    it 'sleeps between attempts' do
      allow(iam).to(receive(:list_access_keys).and_raise(not_propagated_yet))
      allow(self).to(receive(:sleep))
      new_key_usable?(iam, 'AKIANEWKEY123', attempts: 3, delay: 7)
      expect(self).to(have_received(:sleep).with(7).twice)
    end
  end

  describe '#find_primary_key_user' do
    let(:now)      { Time.now                                                                                                                    }
    let(:created)  { now - (45 * 24 * 60 * 60)                                                                                                   }
    let(:other)    { instance_double(Aws::IAM::Types::AccessKeyMetadata, access_key_id: 'AKIAOTHER', user_name: 'other', create_date: created)   }
    let(:matching) { instance_double(Aws::IAM::Types::AccessKeyMetadata, access_key_id: 'AKIAMATCH', user_name: 'matched', create_date: created) }

    before { stub_const('Time', class_double(Time, now: now).as_stubbed_const) }

    it 'returns [user_name, age_days] for the matching access key' do
      expect(find_primary_key_user([other, matching], 'AKIAMATCH')).to(eq(['matched', 45]))
    end

    it 'returns [nil, 0] when no key matches' do
      expect(find_primary_key_user([], 'AKIAMISSING')).to(eq([nil, 0]))
    end
  end

  describe '#parse_cycle_keys_options' do
    it 'parses required args', :aggregate_failures do
      options = parse_cycle_keys_options(%w[--profile dev --username alice])
      expect(options[:profile]).to(eq('dev'))
      expect(options[:username]).to(eq('alice'))
    end

    it 'prints usage to stderr and exits 1 when missing args', :aggregate_failures do
      expect do
        expect { parse_cycle_keys_options(%w[--profile dev]) }
          .to(raise_error(SystemExit) { |e| expect(e.status).to(eq(1)) })
      end.to(output(/username.*Usage:/m).to_stderr)
    end

    %w[-h --help].each do |flag|
      it "exits 0 for #{flag}", :aggregate_failures do
        expect do
          expect { parse_cycle_keys_options([flag]) }
            .to(raise_error(SystemExit) { |e| expect(e.status).to(eq(0)) })
        end.to(output.to_stdout)
      end
    end

    it 'derives the help banner from the program basename, not a hardcoded cycle-keys.rb', :aggregate_failures do
      output = help_output_with_program_name('/usr/local/bin/cycle-keys') { parse_cycle_keys_options(%w[--help]) }
      expect(output).to(include('Usage: cycle-keys options'))
      expect(output).not_to(include('cycle-keys.rb'))
    end
  end

  describe 'error reporting' do
    let(:iam)         { Aws::IAM::Client.new(stub_responses: true)                                                     }
    let(:credentials) { instance_double(IniParse::Document)                                                            }
    let(:cred_hash)   { %w[region aws_access_key_id aws_secret_access_key].zip(%w[us-east-1 AKIACURRENT secret]).to_h  }

    before do
      allow(Aws::IAM::Client).to(receive(:new).and_return(iam))
      allow(credentials).to(receive(:[]).with('dev').and_return(cred_hash))
      iam.stub_responses(:list_access_keys, 'ServiceError')
    end

    it 'writes the failure to stderr, not stdout' do
      expect { process_credential_profile(credentials, 'dev', { profile: 'dev', username: 'alice' }) }
        .to(output(/Error listing access keys/).to_stderr)
    end

    it 'keeps stdout free of the error so a redirected log does not lose it' do
      expect { process_credential_profile(credentials, 'dev', { profile: 'dev', username: 'alice' }) }
        .not_to(output(/Error listing access keys/).to_stdout)
    end

    it 'includes a backtrace rather than the single-line pp form' do
      # full_message renders one frame per line and walks e.cause; pp(e) dropped both.
      expect { process_credential_profile(credentials, 'dev', { profile: 'dev', username: 'alice' }) }
        .to(output(/cycle-keys\.rb:\d+/).to_stderr)
    end
  end

  describe '#process_credential_profile age guard' do
    let(:iam)         { Aws::IAM::Client.new(stub_responses: true)                                                     }
    let(:credentials) { instance_double(IniParse::Document)                                                            }
    let(:cred_hash)   { %w[region aws_access_key_id aws_secret_access_key].zip(%w[us-east-1 AKIACURRENT secret]).to_h  }
    let(:lock_file)   { instance_double(File)                                                                          }

    def stub_key_aged(days)
      iam.stub_responses(:list_access_keys, { access_key_metadata: [{ access_key_id: 'AKIACURRENT', user_name: 'alice', create_date: Time.now - (days * 24 * 60 * 60), status: 'Active' }] })
    end

    before do
      allow(Aws::IAM::Client).to(receive(:new).and_return(iam))
      allow(credentials).to(receive(:[]).with('dev').and_return(cred_hash))
      allow(self).to(receive(:save_credentials))
      allow(File).to(receive(:open).with("#{Dir.home}/.aws/credentials.lock", anything, anything).and_yield(lock_file))
      allow(lock_file).to(receive(:flock))
      iam.stub_responses(:create_access_key, { access_key: { access_key_id: 'AKIANEWKEY123', secret_access_key: 'newsecret', user_name: 'alice', status: 'Active' } })
      allow(iam).to(receive(:update_access_key))
      allow(iam).to(receive(:delete_access_key))
    end

    it 'skips a key one day short of the threshold' do
      stub_key_aged(KEY_AGE_DAYS_THRESHOLD - 1)
      expect(process_credential_profile(credentials, 'dev', { profile: 'dev', username: 'alice' })).to(eq(:too_young))
    end

    it 'rotates a key exactly at the threshold' do
      stub_key_aged(KEY_AGE_DAYS_THRESHOLD)
      expect(process_credential_profile(credentials, 'dev', { profile: 'dev', username: 'alice' })).to(eq(:rotated))
    end

    it 'rotates a too-young key when --force is given' do
      stub_key_aged(1)
      expect(process_credential_profile(credentials, 'dev', { profile: 'dev', username: 'alice', force: true })).to(eq(:rotated))
    end

    it 'still honours the threshold when --force is absent from the options hash' do
      stub_key_aged(1)
      expect(process_credential_profile(credentials, 'dev', { profile: 'dev', username: 'alice' })).to(eq(:too_young))
    end
  end

  describe '#credentials_file' do
    before { allow(ENV).to(receive(:fetch).and_call_original) }

    it 'defaults to ~/.aws/credentials' do
      allow(ENV).to(receive(:fetch).with('AWS_SHARED_CREDENTIALS_FILE', anything)) { |_, default| default }
      expect(credentials_file).to(eq(File.join(Dir.home, '.aws', 'credentials')))
    end

    it 'honours AWS_SHARED_CREDENTIALS_FILE' do
      allow(ENV).to(receive(:fetch).with('AWS_SHARED_CREDENTIALS_FILE', anything).and_return('/tmp/creds'))
      expect(credentials_file).to(eq('/tmp/creds'))
    end
  end

  describe '#run_cycle_keys' do
    let(:credentials_path) { "#{Dir.home}/.aws/credentials" }
    let(:credentials)      { instance_double(IniParse::Document)                   }
    let(:section)          { instance_double(IniParse::Lines::Section, key: 'dev') }

    let(:lock_file) { instance_double(File) }

    before do
      allow(File).to(receive(:exist?).with(credentials_path).and_return(true))
      allow(File).to(receive(:open).with("#{credentials_path}.lock", anything, anything).and_yield(lock_file))
      allow(lock_file).to(receive(:flock))
      allow(IniParse).to(receive(:open).with(credentials_path).and_return(credentials))
      allow(credentials).to(receive(:each).and_yield(section))
    end

    context 'with an SSO profile' do
      before { allow(AwsSso).to(receive(:profile?).with('dev').and_return(true)) }

      it 'has nothing to rotate when the profile is not in the credentials file', :aggregate_failures do
        allow(credentials).to(receive(:each).and_yield(instance_double(IniParse::Lines::Section, key: 'other')))
        allow(self).to(receive(:process_credential_profile))
        expect(capture_stdout { run_cycle_keys({ profile: 'dev', username: 'alice' }) }).to(include("Profile 'dev' signs in with AWS SSO"))
        expect(self).not_to(have_received(:process_credential_profile))
      end

      it 'has nothing to rotate without a credentials file' do
        allow(File).to(receive(:exist?).with(credentials_path).and_return(false))
        expect(capture_stdout { run_cycle_keys({ profile: 'dev', username: 'alice' }) }).to(include('no access key to rotate'))
      end

      it 'still rotates a key that is in the credentials file' do
        allow(self).to(receive(:process_credential_profile).and_return(:rotated))
        run_cycle_keys({ profile: 'dev', username: 'alice' })
        expect(self).to(have_received(:process_credential_profile))
      end
    end

    it 'takes the exclusive lock before reading the credentials file', :aggregate_failures do
      allow(self).to(receive(:process_credential_profile).and_return(:rotated))
      run_cycle_keys({ profile: 'dev', username: 'alice' })
      expect(lock_file).to(have_received(:flock).with(File::LOCK_EX))
      expect(IniParse).to(have_received(:open).with(credentials_path))
    end

    # IniParse.open must not be reached until flock has returned.
    def stub_read_ordering_guard
      locked = false
      allow(lock_file).to(receive(:flock)) { locked = true }
      allow(IniParse).to(receive(:open).with(credentials_path)) do
        raise('read happened outside the lock') unless locked

        credentials
      end
      allow(self).to(receive(:process_credential_profile).and_return(:rotated))
    end

    it 'reads inside the lock, so a concurrent run cannot parse a stale snapshot' do
      stub_read_ordering_guard
      expect { run_cycle_keys({ profile: 'dev', username: 'alice' }) }
        .not_to(raise_error)
    end

    context 'when AWS_SHARED_CREDENTIALS_FILE names another file' do
      let(:credentials_path) { '/tmp/creds' }

      before do
        allow(ENV).to(receive(:fetch).and_call_original)
        allow(ENV).to(receive(:fetch).with('AWS_SHARED_CREDENTIALS_FILE', anything).and_return(credentials_path))
        allow(self).to(receive(:process_credential_profile).and_return(:rotated))
      end

      it 'locks, reads and rotates that file', :aggregate_failures do
        capture_stdout { run_cycle_keys({ profile: 'dev', username: 'alice' }) }
        expect(File).to(have_received(:open).with('/tmp/creds.lock', anything, anything))
        expect(IniParse).to(have_received(:open).with('/tmp/creds'))
        expect(self).to(have_received(:process_credential_profile).with(credentials, 'dev', anything, '/tmp/creds'))
      end
    end

    context 'when no profile in credentials matches the --profile arg' do
      let(:section) { instance_double(IniParse::Lines::Section, key: 'production') }

      it 'raises a clear error naming the missing profile (so cron rotation does not silently stop)' do
        expect { run_cycle_keys({ profile: 'dev', username: 'alice' }) }
          .to(raise_error(RuntimeError, /Profile 'dev' not found in/))
      end
    end

    context 'when the credentials file is missing' do
      before { allow(File).to(receive(:exist?).with(credentials_path).and_return(false)) }

      it 'raises a clear error' do
        expect { run_cycle_keys({ profile: 'dev', username: 'alice' }) }
          .to(raise_error(RuntimeError, /AWS credentials file not found/))
      end
    end

    context 'when process_credential_profile returns :error' do
      before { allow(self).to(receive(:process_credential_profile).and_return(:error)) }

      it 'exits with status 1', :aggregate_failures do
        expect { run_cycle_keys({ profile: 'dev', username: 'alice' }) }
          .to(raise_error(SystemExit) { |e| expect(e.status).to(eq(1)) })
      end
    end

    context 'when process_credential_profile returns :username_mismatch' do
      before { allow(self).to(receive(:process_credential_profile).and_return(:username_mismatch)) }

      it 'exits with status 1', :aggregate_failures do
        expect { run_cycle_keys({ profile: 'dev', username: 'alice' }) }
          .to(raise_error(SystemExit) { |e| expect(e.status).to(eq(1)) })
      end
    end

    context 'when process_credential_profile returns :too_young' do
      before { allow(self).to(receive(:process_credential_profile).and_return(:too_young)) }

      it 'exits with status 0 (success — nothing to rotate)', :aggregate_failures do
        expect { run_cycle_keys({ profile: 'dev', username: 'alice' }) }
          .to(raise_error(SystemExit) { |e| expect(e.status).to(eq(0)) })
      end
    end
  end

  describe '#process_credential_profile' do
    let(:iam)         { Aws::IAM::Client.new(stub_responses: true)                                                    }
    let(:credentials) { instance_double(IniParse::Document)                                                           }
    let(:cred_hash)   { %w[region aws_access_key_id aws_secret_access_key].zip(%w[us-east-1 AKIACURRENT secret]).to_h }
    let(:options)     { { profile: 'dev', username: 'alice' }                                                         }

    before do
      allow(Aws::IAM::Client).to(receive(:new).and_return(iam))
      allow(credentials).to(receive(:[]).with('dev').and_return(cred_hash))
    end

    context 'when list_access_keys raises' do
      before { iam.stub_responses(:list_access_keys, 'ServiceError') }

      it 'returns :error and does not propagate' do
        expect(process_credential_profile(credentials, 'dev', options)).to(eq(:error))
      end
    end

    context 'when no keys exist' do
      before { iam.stub_responses(:list_access_keys, { access_key_metadata: [] }) }

      it 'returns :no_keys' do
        expect(process_credential_profile(credentials, 'dev', options)).to(eq(:no_keys))
      end
    end

    context 'when the primary key user does not match' do
      before do
        iam.stub_responses(:list_access_keys, { access_key_metadata: [{ access_key_id: 'AKIACURRENT', user_name: 'other', create_date: Time.now - (200 * 24 * 60 * 60), status: 'Active' }] })
        allow(iam).to(receive(:delete_access_key))
        allow(iam).to(receive(:update_access_key))
      end

      it 'returns :username_mismatch' do
        expect(process_credential_profile(credentials, 'dev', options)).to(eq(:username_mismatch))
      end

      it 'does not delete any keys (guards run before destructive cleanup)' do
        process_credential_profile(credentials, 'dev', options)
        expect(iam).not_to(have_received(:delete_access_key))
      end
    end

    context 'when the key is too young and --force is not set' do
      before do
        iam.stub_responses(:list_access_keys, { access_key_metadata: [{ access_key_id: 'AKIACURRENT', user_name: 'alice', create_date: Time.now - (10 * 24 * 60 * 60), status: 'Active' }] })
        allow(iam).to(receive(:delete_access_key))
        allow(iam).to(receive(:update_access_key))
      end

      it 'returns :too_young' do
        expect(process_credential_profile(credentials, 'dev', options)).to(eq(:too_young))
      end

      it 'does not delete any keys (guards run before destructive cleanup)' do
        process_credential_profile(credentials, 'dev', options)
        expect(iam).not_to(have_received(:delete_access_key))
      end
    end

    context 'when the key is old enough and the username matches (rotation happy path)' do
      let(:lock_file) { instance_double(File) }

      before do
        iam.stub_responses(:list_access_keys, { access_key_metadata: [{ access_key_id: 'AKIACURRENT', user_name: 'alice', create_date: Time.now - (100 * 24 * 60 * 60), status: 'Active' }, { access_key_id: 'AKIASECONDARY', user_name: 'alice', create_date: Time.now - (100 * 24 * 60 * 60), status: 'Active' }] })
        iam.stub_responses(:create_access_key, { access_key: { access_key_id: 'AKIANEWKEY123', secret_access_key: 'newsecret', user_name: 'alice', status: 'Active' } })
        allow(iam).to(receive(:create_access_key).and_call_original)
        allow(iam).to(receive(:update_access_key).and_call_original)
        allow(iam).to(receive(:delete_access_key).and_call_original)
        allow(self).to(receive(:save_credentials))
        allow(File).to(receive(:open).with("#{Dir.home}/.aws/credentials.lock", anything, anything).and_yield(lock_file))
        allow(lock_file).to(receive(:flock))
      end

      it 'returns :rotated' do
        expect(process_credential_profile(credentials, 'dev', options)).to(eq(:rotated))
      end

      it 'cleans up the secondary key and persists a new one', :aggregate_failures do
        process_credential_profile(credentials, 'dev', options)
        expect(iam).to(have_received(:delete_access_key).with(hash_including(access_key_id: 'AKIASECONDARY')))
        expect(iam).to(have_received(:create_access_key).with(hash_including(user_name: 'alice')))
        expect(self).to(have_received(:save_credentials).with(credentials))
      end

      it 'disables then deletes the old key', :aggregate_failures do
        process_credential_profile(credentials, 'dev', options)
        expect(iam).to(have_received(:update_access_key).with(hash_including(access_key_id: 'AKIACURRENT', status: 'Inactive')))
        expect(iam).to(have_received(:delete_access_key).with(hash_including(access_key_id: 'AKIACURRENT')))
      end

      it 'reports the new key saved into the credentials file it was given' do
        expect { process_credential_profile(credentials, 'dev', options, '/tmp/creds') }
          .to(output(%r{New key saved into: /tmp/creds}).to_stdout)
      end

      it 'retires the old key with a client built from the NEW key, not the key being retired' do
        process_credential_profile(credentials, 'dev', options)
        expect(Aws::IAM::Client).to(
          have_received(:new).with(hash_including(credentials: an_object_having_attributes(access_key_id: 'AKIANEWKEY123')))
        )
      end
    end

    context 'when the new key never becomes usable' do
      let(:lock_file) { instance_double(File) }

      before do
        iam.stub_responses(:list_access_keys, { access_key_metadata: [{ access_key_id: 'AKIACURRENT', user_name: 'alice', create_date: Time.now - (100 * 24 * 60 * 60), status: 'Active' }] })
        iam.stub_responses(:create_access_key, { access_key: { access_key_id: 'AKIANEWKEY123', secret_access_key: 'newsecret', user_name: 'alice', status: 'Active' } })
        allow(self).to(receive(:save_credentials))
        allow(File).to(receive(:open).with("#{Dir.home}/.aws/credentials.lock", anything, anything).and_yield(lock_file))
        allow(lock_file).to(receive(:flock))
        allow(iam).to(receive(:update_access_key))
        allow(iam).to(receive(:delete_access_key))
        allow(self).to(receive(:new_key_usable?).and_return(false))
      end

      it 'returns :error without ever disabling the old key', :aggregate_failures do
        expect(process_credential_profile(credentials, 'dev', options)).to(eq(:error))
        expect(iam).not_to(have_received(:update_access_key).with(hash_including(status: 'Inactive')))
      end

      it 'rolls back by deleting the unusable new key' do
        process_credential_profile(credentials, 'dev', options)
        expect(iam).to(have_received(:delete_access_key).with(hash_including(access_key_id: 'AKIANEWKEY123')))
      end
    end

    context 'when disabling the old key fails after a new key was created' do
      let(:lock_file) { instance_double(File) }

      # Run the rotation and swallow the propagated error so examples can assert the rollback side effects.
      def run_failed_rotation
        process_credential_profile(credentials, 'dev', options)
      rescue Aws::IAM::Errors::ServiceError
        nil
      end

      before do
        iam.stub_responses(:list_access_keys, { access_key_metadata: [{ access_key_id: 'AKIACURRENT', user_name: 'alice', create_date: Time.now - (100 * 24 * 60 * 60), status: 'Active' }] })
        iam.stub_responses(:create_access_key, { access_key: { access_key_id: 'AKIANEWKEY123', secret_access_key: 'newsecret', user_name: 'alice', status: 'Active' } })
        allow(iam).to(receive(:create_access_key).and_call_original)
        allow(iam).to(receive(:delete_access_key).and_call_original)
        # Fail the disable step (status Inactive) so the captured rollback lambda fires; re-activate (Active) succeeds.
        allow(iam).to(receive(:update_access_key)) { |args| raise(Aws::IAM::Errors::ServiceError.new(nil, 'disable failed')) if args[:status] == 'Inactive' }
        allow(self).to(receive(:save_credentials))
        allow(File).to(receive(:open).with("#{Dir.home}/.aws/credentials.lock", anything, anything).and_yield(lock_file))
        allow(lock_file).to(receive(:flock))
      end

      it 'propagates the error after rolling back' do
        expect { process_credential_profile(credentials, 'dev', options) }
          .to(raise_error(Aws::IAM::Errors::ServiceError))
      end

      it 'deletes the newly created key during rollback' do
        run_failed_rotation
        expect(iam).to(have_received(:delete_access_key).with(hash_including(access_key_id: 'AKIANEWKEY123', user_name: 'alice')))
      end

      it 're-activates the original key during rollback' do
        run_failed_rotation
        expect(iam).to(have_received(:update_access_key).with(hash_including(access_key_id: 'AKIACURRENT', status: 'Active')))
      end

      it 'restores the original credentials during rollback', :aggregate_failures do
        run_failed_rotation
        expect(cred_hash['aws_access_key_id']).to(eq('AKIACURRENT'))
        expect(cred_hash['aws_secret_access_key']).to(eq('secret'))
      end
    end
  end

  describe '#disable_and_delete_old_key' do
    let(:iam)        { Aws::IAM::Client.new(stub_responses: true) }
    let(:access_key) { 'AKIAOLDKEY123'                            }
    let(:user_name)  { 'testuser'                                 }
    let(:rollback)   { instance_double(Proc)                      }

    before do
      allow(rollback).to(receive(:call))
      allow(iam).to(receive(:update_access_key).and_call_original)
      allow(iam).to(receive(:delete_access_key).and_call_original)
    end

    it 'disables then deletes the old key', :aggregate_failures do
      disable_and_delete_old_key(iam, access_key, user_name, rollback)
      expect(iam).to(have_received(:update_access_key).with(hash_including(access_key_id: access_key, status: 'Inactive')))
      expect(iam).to(have_received(:delete_access_key).with(hash_including(access_key_id: access_key)))
    end

    it 'calls rollback and raises when disable fails', :aggregate_failures do
      allow(iam).to(receive(:update_access_key).and_raise(Aws::IAM::Errors::ServiceError.new(nil, 'error')))
      expect { disable_and_delete_old_key(iam, access_key, user_name, rollback) }
        .to(raise_error(Aws::IAM::Errors::ServiceError))
      expect(rollback).to(have_received(:call).with('failed to disable old key'))
    end

    it 'calls rollback and raises when delete fails', :aggregate_failures do
      allow(iam).to(receive(:delete_access_key).and_raise(Aws::IAM::Errors::ServiceError.new(nil, 'error')))
      expect { disable_and_delete_old_key(iam, access_key, user_name, rollback) }
        .to(raise_error(Aws::IAM::Errors::ServiceError))
      expect(rollback).to(have_received(:call).with('failed to delete old key'))
    end

    it 'does not call rollback on success' do
      disable_and_delete_old_key(iam, access_key, user_name, rollback)
      expect(rollback).not_to(have_received(:call))
    end

    context 'when the new key has not propagated to IAM yet' do
      let(:not_propagated_yet) { Aws::IAM::Errors::InvalidClientTokenId.new(nil, 'not yet valid') }

      before { allow(self).to(receive(:sleep)) }

      it 'retries the disable until the key is accepted', :aggregate_failures do
        calls = 0
        allow(iam).to(receive(:update_access_key)) { (calls += 1) < 3 ? raise(not_propagated_yet) : true }
        disable_and_delete_old_key(iam, access_key, user_name, rollback)
        expect(iam).to(have_received(:update_access_key).exactly(3).times)
        expect(rollback).not_to(have_received(:call))
      end

      it 'retries the delete until the key is accepted', :aggregate_failures do
        calls = 0
        allow(iam).to(receive(:delete_access_key)) { (calls += 1) < 2 ? raise(not_propagated_yet) : true }
        disable_and_delete_old_key(iam, access_key, user_name, rollback)
        expect(iam).to(have_received(:delete_access_key).twice)
        expect(rollback).not_to(have_received(:call))
      end

      it 'rolls back once the retries are exhausted', :aggregate_failures do
        allow(iam).to(receive(:update_access_key).and_raise(not_propagated_yet))
        expect { disable_and_delete_old_key(iam, access_key, user_name, rollback) }
          .to(raise_error(Aws::IAM::Errors::InvalidClientTokenId))
        expect(iam).to(have_received(:update_access_key).exactly(NEW_KEY_ACTIVATION_ATTEMPTS).times)
        expect(rollback).to(have_received(:call).with('failed to disable old key'))
      end
    end

    context 'when the delete fails after the old key was disabled' do
      let(:after_disable) { instance_double(Proc, call: nil) }

      before { allow(iam).to(receive(:delete_access_key).and_raise(Aws::IAM::Errors::ServiceError.new(nil, 'error'))) }

      it 'uses the post-disable rollback', :aggregate_failures do
        expect { disable_and_delete_old_key(iam, access_key, user_name, rollback, after_disable) }
          .to(raise_error(Aws::IAM::Errors::ServiceError))
        expect(after_disable).to(have_received(:call).with('failed to delete old key'))
        expect(rollback).not_to(have_received(:call))
      end
    end
  end
end
