# frozen_string_literal: true

module DeployPatch; end

RSpec.describe(DeployPatch) do
  let(:ec2) { Aws::EC2::Client.new(stub_responses: true) }
  let(:ssm) { Aws::SSM::Client.new(stub_responses: true) }

  before do
    allow(Aws::EC2::Client).to(receive(:new).and_return(ec2))
    allow(Aws::SSM::Client).to(receive(:new).and_return(ssm))
    allow(self).to(receive(:sleep))
    ssm.stub_responses(:send_command, { command: { command_id: 'cmd-1' } })
  end

  def by_name(**pairs)
    pairs.transform_keys(&:to_s)
  end

  def sent_commands
    requests(ssm, :send_command).map { |params| params[:parameters].transform_keys(&:to_sym)[:commands] }
  end

  def standalone
    %w[i-api api-beta1-standalone]
  end

  def job
    @job ||= AmiJob.new('api', standalone.last, patch: true)
  end

  def quietly(&)
    original = $stderr
    $stderr = StringIO.new
    capture_stdout(&)
  ensure
    $stderr = original
  end

  def requests(client, operation)
    client.api_requests.filter_map { |request| request[:params] if request[:operation_name] == operation }
  end

  def boot(id)
    "#{id}-1111-2222-3333-444444444444"
  end

  def invocation(status, code, boot_id = nil, error: '')
    { status: status, response_code: code, standard_output_content: "Reading package lists...\n#{boot_id}\n", standard_error_content: error }
  end

  def stub_online
    ec2.stub_responses(:describe_instances, { reservations: [{ instances: [{ instance_id: 'i-api', state: { name: 'running' } }] }] })
    ssm.stub_responses(:describe_instance_information, { instance_information_list: [{ instance_id: 'i-api', ping_status: 'Online', last_ping_date_time: Time.now + 60 }] })
  end

  describe '#patch_standalone' do
    it 'installs the pending security updates with the standalone patch policy' do
      ssm.stub_responses(:get_command_invocation, invocation('Success', 0, boot('aaaaaaaa')))
      quietly { patch_standalone(standalone, job) }
      expect([requests(ssm, :send_command).first.slice(:instance_ids, :document_name), sent_commands.first]).to(eq([{ instance_ids: ['i-api'], document_name: 'AWS-RunShellScript' }, PATCH_COMMANDS]))
    end

    it 'waits for the running apt timers and the dpkg lock before upgrading' do
      expect(PATCH_COMMANDS.first(4)).to(eq(['export DEBIAN_FRONTEND=noninteractive', 'systemctl start apt-daily.service apt-daily-upgrade.service || true', 'apt-get -o DPkg::Lock::Timeout=600 update', 'unattended-upgrade -v']))
    end

    it 'does not reboot when no update needs it', :aggregate_failures do
      ssm.stub_responses(:get_command_invocation, invocation('Success', 0, boot('aaaaaaaa')))
      expect(capture_stdout { patch_standalone(standalone, job) }).to(include('api-beta1-standalone is up to date, no reboot needed.'))
      expect(requests(ec2, :reboot_instances)).to(be_empty)
    end

    context 'when an update needs a reboot' do
      before do
        stub_online
        ssm.stub_responses(:get_command_invocation, [invocation('Failed', REBOOT_REQUIRED_CODE, boot('aaaaaaaa')), invocation('Success', 0, boot('aaaaaaaa')), invocation('Success', 0, boot('bbbbbbbb'))])
        quietly { patch_standalone(standalone, job) }
      end

      it 'reboots the instance' do
        expect(requests(ec2, :reboot_instances)).to(eq([{ instance_ids: ['i-api'] }]))
      end

      it 'waits for a new boot with the CodeDeploy agent running' do
        expect(sent_commands).to(eq([PATCH_COMMANDS, READY_COMMANDS, READY_COMMANDS]))
      end

      it 'leaves the job ready for the redeploy' do
        expect(job.snapshot).to(include(state: 'rebooting', name: 'api-beta1-standalone'))
      end
    end

    it 'fails with the end of the error when the update fails', :aggregate_failures do
      ssm.stub_responses(:get_command_invocation, invocation('Failed', 1, error: "line 1\nE: Unable to locate package\nE: dpkg was interrupted\n"))
      expect { quietly { patch_standalone(standalone, job) } }
        .to(raise_error(RuntimeError, /Updating i-api failed \(Failed, 1\): line 1\nE: Unable to locate package\nE: dpkg was interrupted/))
      expect(requests(ec2, :reboot_instances)).to(be_empty)
    end

    it 'gives the update up to the patch time limit' do
      allow(self).to(receive(:wait_for_command_invocation).and_return(Aws::SSM::Types::GetCommandInvocationResult.new(invocation('Success', 0))))
      quietly { patch_standalone(standalone, job) }
      expect(self).to(have_received(:wait_for_command_invocation).with(ssm, 'cmd-1', 'i-api', max_attempts: PATCH_POLL_ATTEMPTS, interval: AMI_POLL_INTERVAL))
    end
  end

  describe '#reboot_standalone' do
    before { stub_online }

    it 'keeps waiting while the instance cannot answer' do
      ssm.stub_responses(:send_command, ['InvalidInstanceId', { command: { command_id: 'cmd-2' } }])
      ssm.stub_responses(:get_command_invocation, invocation('Success', 0, boot('bbbbbbbb')))
      quietly { reboot_standalone(ssm, 'i-api', boot('aaaaaaaa')) }
      expect(requests(ssm, :send_command).size).to(eq(2))
    end

    it 'keeps waiting while the CodeDeploy agent is down' do
      ssm.stub_responses(:get_command_invocation, [invocation('Failed', 3, boot('bbbbbbbb')), invocation('Success', 0, boot('bbbbbbbb'))])
      quietly { reboot_standalone(ssm, 'i-api', boot('aaaaaaaa')) }
      expect(requests(ssm, :send_command).size).to(eq(2))
    end

    it 'gives up after the patch time limit' do
      stub_const('PATCH_TIMEOUT', -1)
      allow(self).to(receive_messages(wait_for_instance_state: nil, wait_for_ssm_online: nil))
      ssm.stub_responses(:get_command_invocation, invocation('Success', 0, boot('aaaaaaaa')))
      expect { quietly { reboot_standalone(ssm, 'i-api', boot('aaaaaaaa')) } }
        .to(raise_error(/Timed out waiting for i-api to come back from its reboot/))
    end
  end

  describe '#boot_id' do
    it 'reads the last boot id of the output' do
      result = Aws::SSM::Types::GetCommandInvocationResult.new(standard_output_content: "#{boot('aaaaaaaa')}\nSetting up libc6\n#{boot('bbbbbbbb')}\n")
      expect(boot_id(result)).to(eq(boot('bbbbbbbb')))
    end

    it 'is nil without one' do
      expect(boot_id(Aws::SSM::Types::GetCommandInvocationResult.new(standard_output_content: nil))).to(be_nil)
    end
  end

  describe '#prepare_and_create_ami' do
    it 'patches after the resize and before the redeploy and the AMI' do
      steps = []
      %i[resize_standalone patch_standalone redeploy_and_check create_ami].each { |step| allow(self).to(receive(step)) { steps << step } }
      prepare_and_create_ami(nil, standalone, {}, AmiJob.new('api', standalone.last, resize: { from: 't3.small', to: 'm5.large', running: true }, patch: true, redeployment: :previous))
      expect(steps).to(eq(%i[resize_standalone patch_standalone redeploy_and_check create_ami]))
    end
  end

  describe '#plan_standalone_chores with --patch-standalone' do
    let(:options) { { profile: 'dev', environment: 'beta1', instance: 'api', 'patch-standalone': true } }

    before { allow(self).to(receive(:deploy_config).and_return({})) }

    it 'patches every AMI build' do
      ec2.stub_responses(:describe_instances, { reservations: [{ instances: [{ instance_id: 'i-api', state: { name: 'running' } }] }] })
      expect(plan_standalone_chores(by_name(api: standalone), options)['api']).to(include(patch: true))
    end

    it 'refuses a stopped instance' do
      ec2.stub_responses(:describe_instances, { reservations: [{ instances: [{ instance_id: 'i-api', state: { name: 'stopped' } }] }] })
      expect { plan_standalone_chores(by_name(api: standalone), options) }
        .to(raise_error(PreflightError, /--patch-standalone needs a running instance: start api-beta1-standalone/))
    end
  end

  describe 'the --patch-standalone option' do
    it 'is parsed' do
      expect(parse_deploy_options(%w[--profile dev --environment beta1 --instance api --patch-standalone])).to(include('patch-standalone': true))
    end

    it 'is described in the dry run' do
      expect(dry_run_build_step(standalone, { patch: true })).to(eq('  build an AMI of api-beta1-standalone after installing its pending updates (and rebooting when they need it)'))
    end

    it 'needs the reboot and Run Command permissions' do
      needs = DeployPermissions.required({ instance: 'api', 'patch-standalone': true }, load_balanced: false, building: true)
      expect(needs[:'patching the standalone instances']).to(include('ec2:RebootInstances', 'ssm:SendCommand', 'ssm:DescribeInstanceInformation'))
    end

    it 'needs --instance with --reset-instances, like --redeploy-latest' do
      expect(instance_required?({ 'reset-instances': true, 'patch-standalone': true })).to(be_truthy)
    end
  end

  describe '#parse_package_changes' do
    let(:log) do
      <<~LOG
        2026-12-10 15:20:01 status installed openssl:arm64 3.0.13-1
        2026-12-10 15:20:02 upgrade openssl:arm64 3.0.13-1 3.0.13-2
        2026-12-10 15:20:03 install linux-image-7.0.0-12:arm64 <none> 7.0.0-12.12
        2026-12-10 16:20:01 upgrade openssl:arm64 3.0.13-2 3.0.13-3
        2026-12-10 16:20:02 remove linux-image-6.9.0-3:arm64 6.9.0-3.3 <none>
        2026-12-10 16:20:03 install tmp-pkg:all <none> 1.0
        2026-12-10 16:20:04 remove tmp-pkg:all 1.0 <none>
      LOG
    end

    let(:expected) do
      [
        { name: 'openssl', from: '3.0.13-1', to: '3.0.13-3' },
        { name: 'linux-image-7.0.0-12', from: nil, to: '7.0.0-12.12' },
        { name: 'linux-image-6.9.0-3', from: '6.9.0-3.3', to: nil }
      ]
    end

    it 'keeps each package once, from its first version to its last, and drops what cancelled out' do
      expect(parse_package_changes(log)).to(eq(expected))
    end

    it 'returns nothing for an empty log' do
      expect(parse_package_changes('')).to(eq([]))
    end
  end

  describe '#package_changes' do
    it 'reads the dpkg logs since the given time on the standalone instance', :aggregate_failures do
      ssm.stub_responses(:get_command_invocation, { status: 'Success', response_code: 0, standard_output_content: "2026-12-10 15:20:02 upgrade curl:arm64 8.1 8.2\n" })
      expect(package_changes('i-api', Time.at(1_796_919_736))).to(eq([{ name: 'curl', from: '8.1', to: '8.2' }]))
      expect(sent_commands.first.join("\n")).to(include('date -d @1796919736', 'zcat -f /var/log/dpkg.log*'))
    end

    it 'fails when the command fails' do
      ssm.stub_responses(:get_command_invocation, { status: 'Failed', response_code: 1 })
      expect { package_changes('i-api', Time.at(0)) }
        .to(raise_error(/listing the package changes of i-api failed \(Failed\)/))
    end
  end

  describe '#success_details' do
    let(:previous)    { by_name(api: 'ami-old', worker: 'ami-old-worker')                      }
    let(:ami_ids)     { by_name(api: 'ami-new', worker: 'ami-new-worker')                      }
    let(:standalones) { by_name(api: standalone, worker: %w[i-worker worker-beta1-standalone]) }

    before { ec2.stub_responses(:describe_images, { images: [{ image_id: 'ami-old', creation_date: '2026-12-10T15:00:00.000Z' }] }) }

    it 'names the AMIs without packages when nothing was patched' do
      expect(success_details(ami_ids, previous, standalones, {})).to(
        eq({ amis: [{ instance: 'api', from: 'ami-old', to: 'ami-new' }, { instance: 'worker', from: 'ami-old-worker', to: 'ami-new-worker' }] })
      )
    end

    it 'adds the package changes of each patched instance', :aggregate_failures do
      ssm.stub_responses(:get_command_invocation, { status: 'Success', response_code: 0, standard_output_content: "2026-12-10 15:20:02 upgrade curl:arm64 8.1 8.2\n" })
      details = success_details(ami_ids, previous, standalones, by_name(api: { patch: true }))
      expect(details[:packages]).to(eq([{ instance: 'api', changes: [{ name: 'curl', from: '8.1', to: '8.2' }] }]))
      expect(sent_commands.first.join).to(include("date -d @#{Time.utc(2026, 12, 10, 15).to_i}"))
    end

    it 'reports a failure to list the packages without failing' do
      allow(self).to(receive(:log_warn))
      details = success_details(ami_ids, by_name(api: nil), standalones, by_name(api: { patch: true }))
      expect(details).to(include(packages_error: 'the previous AMI is unknown'))
    end
  end

  describe '#previous_amis' do
    let(:targets) { { ctx: { ssm_prefix: '/beta/2' } } }

    it 'reads the image parameter of each instance', :aggregate_failures do
      ssm.stub_responses(:get_parameters, { parameters: [{ name: '/beta/2/APIImageId', value: 'ami-old' }] })
      expect(previous_amis(targets, %w[api worker])).to(eq(by_name(api: 'ami-old', worker: nil)))
      expect(requests(ssm, :get_parameters).first[:names]).to(eq(%w[/beta/2/APIImageId /beta/2/WorkerImageId]))
    end

    it 'gives up quietly when SSM fails', :aggregate_failures do
      ssm.stub_responses(:get_parameters, 'AccessDeniedException')
      allow(self).to(receive(:log_warn))
      expect(previous_amis(targets, ['api'])).to(eq({}))
      expect(self).to(have_received(:log_warn).with(/Could not read the current AMIs/))
    end
  end
end
