# frozen_string_literal: true

module DeployPackages; end

RSpec.describe(DeployPackages) do
  let(:ec2)      { Aws::EC2::Client.new(stub_responses: true)                                          }
  let(:ssm)      { Aws::SSM::Client.new(stub_responses: true)                                          }
  let(:previous) { Struct.new(:deployment_id).new('d-latest')                                          }
  let(:options)  { { profile: 'in', environment: 'beta2', instance: 'macos', 'update-packages': true } }
  let(:recorded) { { events: [], sent: [], results: {} }                                               }

  before do
    allow(Aws::EC2::Client).to(receive(:new).and_return(ec2))
    allow(Aws::SSM::Client).to(receive(:new).and_return(ssm))
    allow(Aws::EC2::Resource).to(receive(:new))
    allow(Aws::CodeDeploy::Client).to(receive(:new))
    allow(self).to(receive(:sleep))
    allow(self).to(receive(:notify)) { |event, **payload| events << [event, payload] }
    allow(self).to(receive(:run_standalone_command)) do |_ssm, _instance_id, _commands, comment, **_wait|
      sent << comment
      answer = results.fetch(comment, ['Success', ''])
      answer = answer.length > 1 ? answer.shift : answer.first if answer.first.is_a?(Array)
      status, output, error = answer
      Aws::SSM::Types::GetCommandInvocationResult.new(status: status, response_code: status == 'Success' ? 0 : 1, standard_output_content: output.to_s, standard_error_content: error.to_s)
    end
  end

  def events
    recorded[:events]
  end

  def sent
    recorded[:sent]
  end

  def results
    recorded[:results]
  end

  def standalone
    %w[i-mac macos-beta2-standalone]
  end

  def quietly(&)
    original = $stderr
    $stderr = StringIO.new
    capture_stdout(&)
  ensure
    $stderr = original
  end

  def stub_flow(state: 'running')
    ec2.stub_responses(:describe_instances, { reservations: [{ instances: [{ instance_id: 'i-mac', state: { name: state } }] }] })
    allow(self).to(receive_messages(find_standalone_instance: standalone, find_redeployment: previous))
    allow(self).to(receive(:check_for_other_deploys))
    allow(self).to(receive(:redeploy_latest)) { sent << 'redeploy' }
    allow(self).to(receive(:reboot_standalone)) { sent << 'reboot' }
  end

  def outdated(*formulas)
    results['deploy.rb: list the outdated Homebrew formulas'] = [
      'Success',
      formulas.map { |formula| "#{formula} (1.0) < 1.1\n" }
              .join
    ]
  end

  def health(*answers)
    results['deploy.rb: health check after the package update'] = answers.map { |status| [status, '', status == 'Success' ? '' : 'mongodb extension does not load'] }
  end

  def outcome(run_options = options)
    quietly { update_packages(run_options) }
    nil
  rescue StandardError => e
    e
  end

  describe '#update_packages' do
    before { stub_flow }

    it 'does nothing when no formula is outdated' do
      outdated
      expect([outcome, sent, events]).to(eq([nil, ['deploy.rb: list the outdated Homebrew formulas'], []]))
    end

    it 'backs up Homebrew, upgrades, redeploys and checks the worker' do
      outdated('openssl@3', 'python@3.14')
      health('Success')
      expect([outcome, sent]).to(eq([nil, ['deploy.rb: list the outdated Homebrew formulas', 'deploy.rb: check before the package update', 'deploy.rb: check the health check script', 'deploy.rb: back up Homebrew', 'deploy.rb: upgrade the Homebrew formulas', 'deploy.rb: pin the Homebrew formulas', 'deploy.rb: read the boot session', 'reboot', 'redeploy', 'deploy.rb: health check after the package update', 'deploy.rb: unpin the Homebrew formulas', 'deploy.rb: remove the Homebrew backup']]))
    end

    it 'reboots the Mac with the macOS readiness commands' do
      outdated('zlib')
      health('Success')
      results['deploy.rb: read the boot session'] = %w[Success 1A2B3C4D-0000-4000-8000-00000000ABCD]
      outcome
      expect(self).to(have_received(:reboot_standalone).with(ssm, 'i-mac', '1A2B3C4D-0000-4000-8000-00000000ABCD', MACOS_READY_COMMANDS))
    end

    it 'stops the restart before the reboot when the formulas cannot be pinned' do
      outdated('zlib')
      results['deploy.rb: pin the Homebrew formulas'] = ['Failed', '', 'Error: No such keg']
      health('Success')
      outcome
      expect(sent.first(sent.index('deploy.rb: restore the Homebrew backup'))).not_to(include('reboot'))
    end

    it 'still succeeds when the formulas cannot be unpinned' do
      outdated('zlib')
      health('Success')
      results['deploy.rb: unpin the Homebrew formulas'] = ['Failed', '', 'Error: Permission denied']
      expect([outcome, events.map(&:first)]).to(eq([nil, %i[deploy_succeeded]]))
    end

    it 'reports the upgraded formulas' do
      outdated('openssl@3')
      health('Success')
      outcome
      expect(events).to(eq([[:deploy_succeeded, { upgraded: [{ name: 'openssl@3', from: '1.0', to: '1.1' }] }]]))
    end

    it 'restarts the worker with the latest deployment' do
      outdated('zlib')
      health('Success')
      outcome
      expect(self).to(have_received(:redeploy_latest).with(standalone, having_attributes(instance: 'macos', redeployment: previous)))
    end

    it 'keeps checking while the worker starts' do
      outdated('zlib')
      health('Failed', 'Failed', 'Success')
      expect([outcome, sent.count('deploy.rb: health check after the package update')]).to(eq([nil, 3]))
    end

    it 'ignores lines that are not formula names' do
      results['deploy.rb: list the outdated Homebrew formulas'] = ['Success', "==> Updating Homebrew...\nzlib (1.3.1) < 1.3.2\n"]
      health('Success')
      outcome
      expect(events.last).to(eq([:deploy_succeeded, { upgraded: [{ name: 'zlib', from: '1.3.1', to: '1.3.2' }] }]))
    end

    it 'refuses a stopped Mac' do
      stub_flow(state: 'stopped')
      expect(outcome).to(have_attributes(class: PreflightError, message: 'macos-beta2-standalone is stopped: start it before updating its packages'))
    end

    it 'stops before any change when the health check script is missing' do
      outdated('zlib')
      results['deploy.rb: check the health check script'] = ['Failed', '', '/usr/local/libexec/deploy-rb-healthcheck is missing']
      expect([outcome.class, sent.last]).to(eq([PreflightError, 'deploy.rb: check the health check script']))
    end

    it 'stops before any change without a deployment to restart the worker with' do
      outdated('zlib')
      allow(self).to(receive(:find_redeployment).and_return(nil))
      expect([outcome.message, sent]).to(eq(['No worker deployment to restart macos-beta2-standalone with', ['deploy.rb: list the outdated Homebrew formulas']]))
    end

    it 'stops before any change when the backup fails' do
      outdated('zlib')
      results['deploy.rb: back up Homebrew'] = ['Failed', '', 'No space left on device']
      expect([outcome.class, sent.include?('deploy.rb: upgrade the Homebrew formulas')]).to(eq([RuntimeError, false]))
    end

    it 'only plans in a dry run' do
      outdated('zlib')
      expect([outcome(options.merge('dry-run': true)), sent.last]).to(eq([nil, 'deploy.rb: check the health check script']))
    end

    context 'when the worker fails its health check' do
      before do
        stub_const('MACOS_HEALTHCHECK_ATTEMPTS', 2)
        outdated('php')
      end

      it 'restores the backup, restarts the worker and reports a rollback' do
        health('Failed', 'Failed', 'Success')
        error = outcome
        expect([error.class, sent.last(8)]).to(eq([DeployErrors::RolledBack, ['deploy.rb: unpin the Homebrew formulas', 'deploy.rb: restore the Homebrew backup', 'deploy.rb: pin the Homebrew formulas', 'deploy.rb: read the boot session', 'reboot', 'redeploy', 'deploy.rb: health check after the package update', 'deploy.rb: unpin the Homebrew formulas']]))
      end

      it 'pins the restored formulas so the restart cannot upgrade them again' do
        health('Failed', 'Failed', 'Success')
        outcome
        after_restore = sent.drop(sent.index('deploy.rb: restore the Homebrew backup'))
        expect(after_restore.index('deploy.rb: pin the Homebrew formulas')).to(be < after_restore.index('redeploy'))
      end

      it 'notifies the rollback' do
        health('Failed', 'Failed', 'Success')
        outcome
        expect(events.map(&:first)).to(eq(%i[rollback_started rollback_done]))
      end

      it 'needs a human when the restored worker fails too' do
        health('Failed', 'Failed', 'Failed', 'Failed')
        error = outcome
        expect([error.class, events.map(&:first)]).to(eq([DeployErrors::NeedsHuman, %i[rollback_started rollback_failed]]))
      end

      it 'leaves the upgrade in place with --skip-rollback' do
        health('Failed', 'Failed')
        expect([outcome(options.merge('skip-rollback': true)).class, sent.include?('deploy.rb: restore the Homebrew backup')]).to(eq([RuntimeError, false]))
      end
    end

    it 'rolls back when the upgrade itself fails' do
      outdated('zlib')
      results['deploy.rb: upgrade the Homebrew formulas'] = ['Failed', '', 'Error: Permission denied']
      health('Success')
      expect(outcome.class).to(eq(DeployErrors::RolledBack))
    end
  end

  describe 'the SSM commands' do
    it 'writes no file in /tmp, where the brew user could plant a symlink for root to follow' do
      expect((MACOS_OUTDATED_COMMANDS + MACOS_BACKUP_COMMANDS).join("\n")).not_to(include('/tmp/'))
    end

    it 'skips the pinned formulas' do
      expect(MACOS_OUTDATED_COMMANDS.join("\n")).to(include('list --pinned', 'grep -qxF'))
    end

    it 'backs up and restores the whole Homebrew prefix, php.ini and the PECL extensions included' do
      expect([MACOS_BACKUP_COMMANDS.join("\n"), MACOS_RESTORE_COMMANDS]).to(match([include('cp -cRp /opt/homebrew /opt/homebrew.deploy-rb'), include('mv /opt/homebrew.deploy-rb /opt/homebrew')]))
    end

    it 'pins only the formulas that are not pinned yet, and unpins only those' do
      expect([MACOS_FREEZE_COMMANDS.join("\n"), MACOS_THAW_COMMANDS.join("\n")]).to(match([include('list --pinned', 'grep -qxF', 'pin < /var/db/deploy-rb.frozen-formulas'), include('unpin < /var/db/deploy-rb.frozen-formulas', 'rm -f /var/db/deploy-rb.frozen-formulas')]))
    end

    it 'keeps the pinned list out of /tmp, where the brew user could plant a symlink for root to follow' do
      expect((MACOS_FREEZE_COMMANDS + MACOS_THAW_COMMANDS).join("\n")).not_to(include('/tmp/'))
    end

    it 'reads the macOS boot session and the CodeDeploy agent to tell a finished reboot' do
      expect(MACOS_READY_COMMANDS).to(eq(['sysctl -n kern.bootsessionuuid', 'pgrep -qf codedeploy-agent']))
    end

    it 'clones Homebrew so the backup is quick and takes no space' do
      expect(MACOS_BACKUP_COMMANDS).to(include('errors="$(cp -cRp /opt/homebrew /opt/homebrew.deploy-rb 2>&1 >/dev/null || true)"'))
    end

    it 'runs Homebrew as its owner, never as root' do
      expect((MACOS_OUTDATED_COMMANDS + MACOS_UPGRADE_COMMANDS).grep(/brew /)).to(all(include('sudo -u ec2-user -H')))
    end

    it 'runs the health check only when root owns it' do
      expect(MACOS_HEALTHCHECK_COMMANDS.last(2)).to(eq(['test -x /usr/local/libexec/deploy-rb-healthcheck || { echo \'/usr/local/libexec/deploy-rb-healthcheck is not executable\' >&2; exit 1; }', 'exec /usr/local/libexec/deploy-rb-healthcheck']))
    end
  end

  describe 'the --update-packages option' do
    def usage_error(*extra)
      output = StringIO.new
      original = $stderr
      $stderr = output
      begin
        parse_deploy_options(%w[--environment beta2 --profile in --update-packages] + extra)
      rescue SystemExit
        output.string
      ensure
        $stderr = original
      end
    end

    it 'is parsed for the macos instance' do
      expect(parse_deploy_options(%w[--profile in --environment beta2 --instance macos --update-packages])).to(include('update-packages': true))
    end

    it 'works on the macos instance only' do
      expect(usage_error('--instance', 'api')).to(include('--update-packages works on --instance macos only'))
    end

    it 'cannot be combined with the AMI build options' do
      expect(usage_error('--instance', 'macos', '--redeploy-latest', '--ami', 'ami-1')).to(include('--update-packages cannot be used with --redeploy-latest, --ami'))
    end

    it 'needs the SSM, redeploy and lock permissions only' do
      needs = DeployPermissions.required(options, load_balanced: false, building: true)
      expect(needs).to(eq({ 'holding the deploy lock': %w[ssm:PutParameter ssm:GetParameter ssm:DeleteParameter], 'updating the packages': %w[ec2:DescribeInstances ec2:RebootInstances ssm:DescribeInstanceInformation ssm:GetCommandInvocation ssm:SendCommand], 'redeploying the standalone instances': needs[:'redeploying the standalone instances'], 'looking for other deploys': %w[codedeploy:ListDeployments codedeploy:ListDeploymentInstances] }))
    end

    it 'runs the update under the deploy lock' do
      allow(self).to(receive_messages(check_credentials: 'arn:aws:iam::123456789012:user/ci', check_permissions: nil))
      allow(self).to(receive(:with_deploy_lock).and_yield)
      allow(self).to(receive(:update_packages))
      quietly { run_deployment(options) }
      expect(self).to(have_received(:update_packages).with(options))
    end
  end

  describe '#parse_outdated_formula' do
    it 'reads the installed and latest versions' do
      expect(parse_outdated_formula('openssl@3 (3.6.0) < 3.6.1')).to(eq({ name: 'openssl@3', from: '3.6.0', to: '3.6.1' }))
    end

    it 'keeps the highest of several installed versions' do
      expect(parse_outdated_formula('php (8.5.12_1, 8.10.0, 8.6.0) < 8.10.1')).to(eq({ name: 'php', from: '8.10.0', to: '8.10.1' }))
    end

    it 'reads a formula whose version differs without being lower' do
      expect(parse_outdated_formula('node (25.2.0) != 25.2.1')).to(eq({ name: 'node', from: '25.2.0', to: '25.2.1' }))
    end

    it 'ignores lines that are not outdated formulas' do
      expect(['==> Updating Homebrew...', 'zlib', ''].map { |line| parse_outdated_formula(line) }).to(all(be_nil))
    end
  end
end
