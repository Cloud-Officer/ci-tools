# frozen_string_literal: true

module DeployRootVolume; end

RSpec.describe(DeployRootVolume) do
  let(:ec2)      { Aws::EC2::Client.new(stub_responses: true)                                              }
  let(:ssm)      { Aws::SSM::Client.new(stub_responses: true)                                              }
  let(:events)   { []                                                                                      }
  let(:previous) { Struct.new(:deployment_id).new('d-latest')                                              }
  let(:options)  { { profile: 'in', environment: 'beta2', instance: 'macos', 'replace-root-volume': true } }

  before do
    allow(Aws::EC2::Client).to(receive(:new).and_return(ec2))
    allow(Aws::SSM::Client).to(receive(:new).and_return(ssm))
    allow(Aws::EC2::Resource).to(receive(:new))
    allow(Aws::CodeDeploy::Client).to(receive(:new))
    allow(self).to(receive(:sleep))
    allow(self).to(receive(:notify)) { |event, **payload| events << [event, payload] }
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

  def requests(client, operation)
    client.api_requests.filter_map { |request| request[:params] if request[:operation_name] == operation }
  end

  def image(id, name, created = '2026-11-14T18:19:53.000Z')
    { image_id: id, name: name, architecture: 'arm64_mac', creation_date: created }
  end

  def instance(state: 'running', image_id: 'ami-current', volume: 'vol-old', root_image: nil, preflight: nil)
    mappings = volume ? [{ device_name: '/dev/sda1', ebs: { volume_id: volume } }] : []
    tags = root_image ? [{ key: 'deploy-rb:root-image', value: root_image }] : []
    tags << { key: 'deploy-rb:preflight', value: preflight } if preflight
    { reservations: [{ instances: [{ instance_id: 'i-mac', image_id: image_id, architecture: 'arm64_mac', state: { name: state }, root_device_name: '/dev/sda1', block_device_mappings: mappings, tags: tags }] }] }
  end

  def mac(**)
    data = instance(**)[:reservations].first[:instances].first
    Aws::EC2::Types::Instance.new(**data, state: Aws::EC2::Types::InstanceState.new(**data[:state]), tags: data[:tags].map { |tag| Aws::EC2::Types::Tag.new(**tag) })
  end

  def listed_images(latest = 'ami-latest')
    current = image('ami-current', 'amzn-ec2-macos-27.2-20261107-015850-arm64', '2026-11-08T01:49:26.000Z')
    [current, image(latest, 'amzn-ec2-macos-27.2.1-20261114-012310-arm64'), image('ami-older', 'amzn-ec2-macos-27.0-20260918-030202-arm64', '2026-09-22T18:50:14.000Z')]
  end

  def stub_images(latest = 'ami-latest')
    ec2.stub_responses(:describe_images, { images: listed_images(latest) })
  end

  def online(at = Time.now + 60, version: '27.2.1')
    { instance_information_list: [{ instance_id: 'i-mac', ping_status: 'Online', last_ping_date_time: at, platform_version: version }] }
  end

  def stub_swap(states: %w[succeeded])
    ec2.stub_responses(:describe_instances, instance)
    ec2.stub_responses(:create_replace_root_volume_task, { replace_root_volume_task: { replace_root_volume_task_id: 'replacevol-1' } })
    ec2.stub_responses(:describe_replace_root_volume_tasks, states.map { |state| { replace_root_volume_tasks: [{ replace_root_volume_task_id: 'replacevol-1', task_state: state }] } })
    ec2.stub_responses(:describe_tags, { tags: [{ key: 'UserDataCompleted', value: (Time.now + 300).utc.iso8601, resource_id: 'i-mac' }] })
    ssm.stub_responses(:describe_instance_information, online)
  end

  def stub_flow
    allow(self).to(receive_messages(find_standalone_instance: standalone, find_redeployment: previous))
    allow(self).to(receive(:check_for_other_deploys))
    allow(self).to(receive(:redeploy_latest))
  end

  def replacements
    requests(ec2, :create_replace_root_volume_task)
  end

  def outcome(run_options = options)
    quietly { replace_root_volume(run_options) }
    nil
  rescue StandardError => e
    e
  end

  describe '#latest_macos_image' do
    before { ssm.stub_responses(:describe_instance_information, online) }

    it 'picks the newest Amazon AMI of the macOS version the instance runs' do
      stub_images
      expect(latest_macos_image(ec2, mac)).to(eq('ami-latest'))
    end

    it 'lists the Amazon AMIs of the same major version and architecture' do
      stub_images
      latest_macos_image(ec2, mac)
      expect(requests(ec2, :describe_images).last).to(include(owners: ['amazon'], filters: include({ name: 'name', values: ['amzn-ec2-macos-27.*'] }, { name: 'architecture', values: ['arm64_mac'] })))
    end

    it 'reads the macOS version from SSM when the launch AMI is gone' do
      ec2.stub_responses(:describe_images, [{ images: listed_images }])
      expect([latest_macos_image(ec2, mac(image_id: 'ami-gone')), requests(ec2, :describe_images).length]).to(eq(['ami-latest', 1]))
    end

    it 'falls back to the name of the current AMI when SSM has no version' do
      ssm.stub_responses(:describe_instance_information, online(version: nil))
      ec2.stub_responses(:describe_images, [{ images: [image('ami-current', 'amzn-ec2-macos-26.7.2-20261107-014754-arm64')] }, { images: listed_images }])
      latest_macos_image(ec2, mac)
      expect(requests(ec2, :describe_images).last[:filters]).to(include({ name: 'name', values: ['amzn-ec2-macos-26.*'] }))
    end

    it 'keeps the current AMI when no other one is listed' do
      ec2.stub_responses(:describe_images, { images: [] })
      expect(latest_macos_image(ec2, mac(root_image: 'ami-swapped'))).to(eq('ami-swapped'))
    end

    it 'needs --ami when neither SSM nor the current AMI tells the version' do
      ssm.stub_responses(:describe_instance_information, { instance_information_list: [] })
      ec2.stub_responses(:describe_images, { images: [image('ami-custom', 'golden-mac')] })
      expect { latest_macos_image(ec2, mac(image_id: 'ami-custom')) }
        .to(raise_error(PreflightError, /Cannot tell the macOS version of i-mac \(not in SSM, and ami-custom is not a known macOS AMI\): pass --ami/))
    end
  end

  describe '#current_root_image' do
    it 'is the AMI recorded after the last root volume replacement' do
      expect(current_root_image(mac(root_image: 'ami-swapped'))).to(eq('ami-swapped'))
    end

    it 'is the launch AMI before any replacement' do
      expect(current_root_image(mac)).to(eq('ami-current'))
    end
  end

  describe '#wait_for_root_volume_task' do
    it 'waits for the replacement to succeed' do
      ec2.stub_responses(:describe_replace_root_volume_tasks, %w[pending in-progress succeeded].map { |state| { replace_root_volume_tasks: [{ task_state: state }] } })
      wait_for_root_volume_task(ec2, 'replacevol-1', Time.now + 60)
      expect(requests(ec2, :describe_replace_root_volume_tasks).length).to(eq(3))
    end

    it 'fails with the replacement' do
      ec2.stub_responses(:describe_replace_root_volume_tasks, { replace_root_volume_tasks: [{ task_state: 'failed-detached' }] })
      expect { wait_for_root_volume_task(ec2, 'replacevol-1', Time.now + 60) }
        .to(raise_error(RuntimeError, 'Root volume replacement replacevol-1 is failed-detached'))
    end

    it 'gives up at the deadline' do
      ec2.stub_responses(:describe_replace_root_volume_tasks, { replace_root_volume_tasks: [{ task_state: 'pending' }] })
      expect { wait_for_root_volume_task(ec2, 'replacevol-1', Time.now - 1) }
        .to(raise_error(RuntimeError, /Timed out waiting for root volume replacement replacevol-1/))
    end
  end

  describe '#user_data_completed_at' do
    it 'reads when the bootstrap finished' do
      ec2.stub_responses(:describe_tags, { tags: [{ key: 'UserDataCompleted', value: '2026-11-30T15:00:00Z' }] })
      expect(user_data_completed_at(ec2, 'i-mac')).to(eq(Time.utc(2026, 11, 30, 15)))
    end

    it 'is nil without the tag or with a value it cannot read' do
      ec2.stub_responses(:describe_tags, [{ tags: [] }, { tags: [{ key: 'UserDataCompleted', value: 'yes' }] }])
      expect([user_data_completed_at(ec2, 'i-mac'), user_data_completed_at(ec2, 'i-mac')]).to(eq([nil, nil]))
    end
  end

  describe '#wait_for_bootstrap' do
    before { stub_swap }

    it 'waits for a bootstrap newer than the replacement' do
      ec2.stub_responses(:describe_tags, [{ tags: [{ key: 'UserDataCompleted', value: '2026-01-01T00:00:00Z' }] }, { tags: [{ key: 'UserDataCompleted', value: (Time.now + 300).utc.iso8601 }] }])
      wait_for_bootstrap(ec2, 'i-mac', Time.now)
      expect(requests(ec2, :describe_tags).length).to(eq(2))
    end

    it 'gives up when the bootstrap does not finish' do
      stub_const('MACOS_BOOTSTRAP_TIMEOUT', 0)
      ec2.stub_responses(:describe_tags, { tags: [{ key: 'UserDataCompleted', value: '2026-01-01T00:00:00Z' }] })
      expect { wait_for_bootstrap(ec2, 'i-mac', Time.now) }
        .to(raise_error(RuntimeError, /Timed out waiting for the bootstrap of i-mac to set a new UserDataCompleted tag/))
    end

    context 'when ec2-macos-init has finished' do
      def since
        @since ||= Time.now - 60
      end

      before do
        stub_const('MACOS_INIT_CHECK_EVERY', 1)
        ec2.stub_responses(:describe_tags, { tags: [{ key: 'UserDataCompleted', value: '2026-01-01T00:00:00Z' }] })
        ssm.stub_responses(:send_command, { command: { command_id: 'c-1' } })
      end

      def quietly_fail
        yield
      rescue RuntimeError
        nil
      end

      def init_output(finished, errors = '')
        { status: 'Success', response_code: 0, standard_output_content: "#{finished.strftime('%s')}\n#{errors}" }
      end

      it 'fails at once when the bootstrap did not tag the instance' do
        ssm.stub_responses(:get_command_invocation, init_output(Time.now, '] and err: exit status 10'))
        expect { wait_for_bootstrap(ec2, 'i-mac', since) }
          .to(raise_error(RuntimeError, /The bootstrap of i-mac failed: ec2-macos-init finished at .* without a new UserDataCompleted tag \(\] and err: exit status 10\)/))
      end

      it 'points to the ec2-macos-init log when no error line was found' do
        ssm.stub_responses(:get_command_invocation, init_output(Time.now))
        expect { wait_for_bootstrap(ec2, 'i-mac', since) }
          .to(raise_error(RuntimeError, %r{see /var/log/amazon/ec2/ec2-macos-init.log}))
      end

      it 'reads the history of this instance' do
        ssm.stub_responses(:get_command_invocation, init_output(Time.now))
        quietly_fail { wait_for_bootstrap(ec2, 'i-mac', since) }
        expect(requests(ssm, :send_command).first[:parameters].values.join).to(include('/usr/local/aws/ec2-macos-init/instances/i-mac/history.json'))
      end

      it 'keeps waiting while the history is older than the replacement' do
        stub_const('MACOS_BOOTSTRAP_TIMEOUT', 0)
        ssm.stub_responses(:get_command_invocation, init_output(since - 3600))
        expect { wait_for_bootstrap(ec2, 'i-mac', since) }
          .to(raise_error(RuntimeError, /Timed out waiting for the bootstrap/))
      end

      it 'keeps waiting while ec2-macos-init has not written its history' do
        stub_const('MACOS_BOOTSTRAP_TIMEOUT', 0)
        ssm.stub_responses(:get_command_invocation, { status: 'Success', response_code: 0, standard_output_content: '' })
        expect { wait_for_bootstrap(ec2, 'i-mac', since) }
          .to(raise_error(RuntimeError, /Timed out waiting for the bootstrap/))
      end

      it 'keeps waiting when the check cannot run' do
        stub_const('MACOS_BOOTSTRAP_TIMEOUT', 0)
        ssm.stub_responses(:send_command, 'InvalidInstanceId')
        expect { wait_for_bootstrap(ec2, 'i-mac', since) }
          .to(raise_error(RuntimeError, /Timed out waiting for the bootstrap/))
      end

      it 'passes when the tag arrives with the history' do
        ec2.stub_responses(:describe_tags, [{ tags: [] }, { tags: [{ key: 'UserDataCompleted', value: Time.now.utc.iso8601 }] }])
        ssm.stub_responses(:get_command_invocation, init_output(Time.now))
        expect { wait_for_bootstrap(ec2, 'i-mac', since) }
          .not_to(raise_error)
      end
    end
  end

  describe '#replace_root_volume' do
    before do
      stub_swap
      stub_images
      stub_flow
    end

    it 'replaces the root volume with the newest AMI and keeps the old volume until the redeploy passes' do
      quietly { replace_root_volume(options) }
      expect(replacements).to(contain_exactly(include(instance_id: 'i-mac', image_id: 'ami-latest', delete_replaced_root_volume: false)))
    end

    it 'redeploys the latest worker deployment after the bootstrap' do
      quietly { replace_root_volume(options) }
      expect(self).to(have_received(:redeploy_latest).with(standalone, having_attributes(instance: 'macos', redeployment: previous)))
    end

    it 'checks the worker deployment group and the other deploys first' do
      quietly { replace_root_volume(options) }
      expect(self).to(have_received(:check_for_other_deploys).with(['worker'], { MACOS_CODEDEPLOY_APPLICATION => standalone }, nil, options))
    end

    it 'deletes the previous root volume once the redeploy passed' do
      quietly { replace_root_volume(options) }
      expect([requests(ec2, :delete_volume), events.last]).to(eq([[{ volume_id: 'vol-old' }], [:deploy_succeeded, {}]]))
    end

    it 'keeps going when the previous root volume cannot be deleted' do
      ec2.stub_responses(:delete_volume, 'VolumeInUse')
      quietly { replace_root_volume(options) }
      expect(events.last).to(eq([:deploy_succeeded, {}]))
    end

    it 'uses the AMI it is given' do
      quietly { replace_root_volume(options.merge(ami: 'ami-given')) }
      expect(replacements.first).to(include(image_id: 'ami-given'))
    end

    it 'does nothing when the instance already runs the newest AMI' do
      ec2.stub_responses(:describe_images, { images: [image('ami-current', 'amzn-ec2-macos-27.2.1-20261114-012310-arm64')] })
      output = quietly { replace_root_volume(options) }
      expect([replacements, output]).to(match([be_empty, include('already runs ami-current')]))
    end

    it 'does nothing when the last replacement already put the newest AMI on the root volume' do
      ec2.stub_responses(:describe_instances, instance(image_id: 'ami-gone', root_image: 'ami-latest'))
      output = quietly { replace_root_volume(options) }
      expect([replacements, output]).to(match([be_empty, include('already runs ami-latest')]))
    end

    it 'records the AMI now on the root volume' do
      quietly { replace_root_volume(options) }
      expect(requests(ec2, :create_tags)).to(eq([{ resources: ['i-mac'], tags: [{ key: 'deploy-rb:root-image', value: 'ami-latest' }] }]))
    end

    it 'still succeeds when the AMI cannot be recorded' do
      ec2.stub_responses(:create_tags, 'UnauthorizedOperation')
      quietly { replace_root_volume(options) }
      expect(events.last).to(eq([:deploy_succeeded, {}]))
    end

    it 'changes nothing in a dry run' do
      output = quietly { replace_root_volume(options.merge('dry-run': true)) }
      expect([replacements, output]).to(match([be_empty, include('DRY RUN: a real run would replace the root volume vol-old of macos-beta2-standalone (ami-current) with ami-latest')]))
    end

    it 'refuses a stopped instance' do
      ec2.stub_responses(:describe_instances, instance(state: 'stopped'))
      expect { quietly { replace_root_volume(options) } }
        .to(raise_error(PreflightError, /macos-beta2-standalone is stopped: start it/))
    end

    it 'refuses an instance without an EBS root volume' do
      ec2.stub_responses(:describe_instances, instance(volume: nil))
      expect { quietly { replace_root_volume(options) } }
        .to(raise_error(PreflightError, /no EBS root volume/))
    end

    context 'when the redeploy fails' do
      before { allow(self).to(receive(:redeploy_latest).and_raise(RuntimeError, 'CodeDeploy d-1 is Failed')) }

      it 'reports a rollback' do
        expect { quietly { replace_root_volume(options) } }
          .to(raise_error(DeployErrors::RolledBack, /back on its previous root volume vol-old: CodeDeploy d-1 is Failed/))
      end

      it 'puts the previous root volume back and deletes the failed one' do
        outcome
        expect(replacements.last).to(include(volume_id: 'vol-old', delete_replaced_root_volume: true))
      end

      it 'notifies the rollback and keeps the previous volume' do
        outcome
        expect([events.map(&:first), requests(ec2, :delete_volume)]).to(eq([%i[rollback_started rollback_done], []]))
      end

      it 'records the AMI of the previous volume, since EC2 keeps reporting the failed one' do
        outcome
        expect(requests(ec2, :create_tags)).to(eq([{ resources: ['i-mac'], tags: [{ key: 'deploy-rb:root-image', value: 'ami-current' }] }]))
      end

      it 'records the AMI tagged before the swap when there was one' do
        ec2.stub_responses(:describe_instances, instance(image_id: 'ami-launch', root_image: 'ami-current'))
        outcome
        expect(requests(ec2, :create_tags).last[:tags]).to(eq([{ key: 'deploy-rb:root-image', value: 'ami-current' }]))
      end

      def ping_during_replacement
        during = nil
        ec2.stub_responses(
          :describe_replace_root_volume_tasks,
          lambda { |_|
            during = Time.now
            { replace_root_volume_tasks: [{ task_state: 'succeeded' }] }
          }
        )
        ssm.stub_responses(:describe_instance_information, [online, online, ->(_) { online(during) }, online(Time.now + 120)])
      end

      it 'waits for an SSM ping after the previous volume is back' do
        ping_during_replacement
        outcome
        expect(requests(ssm, :describe_instance_information).length).to(eq(4))
      end

      it 'needs a human when the previous volume cannot be put back' do
        ec2.stub_responses(:create_replace_root_volume_task, [{ replace_root_volume_task: { replace_root_volume_task_id: 'replacevol-1' } }, 'IncorrectState'])
        expect { quietly { replace_root_volume(options) } }
          .to(raise_error(DeployErrors::NeedsHuman, /and so did putting vol-old back on macos-beta2-standalone/))
      end

      it 'notifies a failed rollback' do
        ec2.stub_responses(:create_replace_root_volume_task, [{ replace_root_volume_task: { replace_root_volume_task_id: 'replacevol-1' } }, 'IncorrectState'])
        outcome
        expect(events.map(&:first)).to(eq(%i[rollback_started rollback_failed]))
      end

      it 'leaves the new volume with --skip-rollback' do
        error = outcome(options.merge('skip-rollback': true))
        expect([error.message, replacements.length]).to(eq(['CodeDeploy d-1 is Failed', 1]))
      end
    end

    it 'tries again after a rollback even though EC2 reports the failed AMI' do
      ec2.stub_responses(:describe_instances, instance(image_id: 'ami-latest', root_image: 'ami-current'))
      quietly { replace_root_volume(options) }
      expect(replacements.first).to(include(image_id: 'ami-latest'))
    end

    context 'with a deploy-rb:preflight tag' do
      def stub_preflight(status, stderr = '')
        ec2.stub_responses(:describe_instances, instance(preflight: '/usr/local/bin/check-env'))
        ssm.stub_responses(:send_command, { command: { command_id: 'cmd-1' } })
        ssm.stub_responses(:get_command_invocation, { status: status, response_code: status == 'Success' ? 0 : 1, standard_error_content: stderr })
      end

      it 'runs the tagged command on the instance before the swap' do
        stub_preflight('Success')
        quietly { replace_root_volume(options) }
        expect([requests(ssm, :send_command).first[:parameters].transform_keys(&:to_sym), replacements.length]).to(eq([{ commands: ['/usr/local/bin/check-env'] }, 1]))
      end

      it 'stops before any change when the command fails' do
        stub_preflight('Failed', "environment file cannot be generated\n")
        error = outcome
        expect([error.class, error.message, replacements, events]).to(match([PreflightError, /deploy-rb:preflight check failed on macos-beta2-standalone \(Failed, 1\): environment file cannot be generated/, [], []]))
      end

      it 'runs it in a dry run too' do
        stub_preflight('Failed')
        expect(outcome(options.merge('dry-run': true))).to(be_a(PreflightError))
      end
    end

    it 'sends no preflight command without the tag' do
      quietly { replace_root_volume(options) }
      expect(requests(ssm, :send_command)).to(be_empty)
    end

    it 'rolls back when the replacement itself fails after the swap' do
      allow(self).to(receive(:wait_for_bootstrap).and_raise(RuntimeError, 'Timed out waiting for the bootstrap'))
      expect { quietly { replace_root_volume(options) } }
        .to(raise_error(DeployErrors::RolledBack, /Timed out waiting for the bootstrap/))
    end

    it 'stops before any rollback when the replacement task fails' do
      ec2.stub_responses(:describe_replace_root_volume_tasks, { replace_root_volume_tasks: [{ task_state: 'failed' }] })
      error = outcome
      expect([error.message, replacements.length]).to(eq(['Root volume replacement replacevol-1 is failed', 1]))
    end
  end

  describe 'the --replace-root-volume option' do
    def usage_error(*extra)
      output = StringIO.new
      original = $stderr
      $stderr = output
      begin
        parse_deploy_options(%w[--environment beta2 --profile in --replace-root-volume] + extra)
      rescue SystemExit
        output.string
      ensure
        $stderr = original
      end
    end

    it 'is parsed for the macos instance' do
      expect(parse_deploy_options(%w[--profile in --environment beta2 --instance macos --replace-root-volume --ami ami-1])).to(include('replace-root-volume': true, ami: 'ami-1'))
    end

    it 'works on the macos instance only' do
      expect(usage_error('--instance', 'worker')).to(include('--replace-root-volume works on --instance macos only'))
    end

    it 'cannot be combined with the AMI build options' do
      expect(usage_error('--instance', 'macos', '--redeploy-latest', '--patch-standalone')).to(include('--replace-root-volume cannot be used with --redeploy-latest, --patch-standalone'))
    end

    it 'needs the root volume, redeploy and lock permissions only' do
      needs = DeployPermissions.required(options, load_balanced: false, building: true)
      expect(needs.keys).to(eq([:'holding the deploy lock', :'replacing the root volume', :'redeploying the standalone instances', :'looking for other deploys']))
    end

    it 'lists the root volume actions' do
      needs = DeployPermissions.required(options.merge('skip-lock': true, 'skip-other-deploy-check': true), load_balanced: false, building: true)
      expect(needs[:'replacing the root volume']).to(include('ec2:CreateReplaceRootVolumeTask', 'ec2:DescribeReplaceRootVolumeTasks', 'ec2:DeleteVolume'))
    end

    it 'runs the replacement under the deploy lock instead of an AMI build' do
      allow(self).to(receive_messages(check_credentials: 'arn:aws:iam::123456789012:user/ci', check_permissions: nil))
      allow(self).to(receive(:with_deploy_lock).and_yield)
      allow(self).to(receive(:replace_root_volume))
      quietly { run_deployment(options) }
      expect(self).to(have_received(:replace_root_volume).with(options))
    end
  end
end
