# frozen_string_literal: true

module Deploy
  module RootVolume
    MACOS_INSTANCE = 'macos'
    MACOS_CODEDEPLOY_APPLICATION = 'worker'
    MACOS_IMAGE_OWNER = 'amazon'
    MACOS_IMAGE_MAJOR = /\Aamzn-ec2-macos-(?<major>\d+)[.-]/
    MACOS_ROOT_IMAGE_TAG = 'deploy-rb:root-image'
    MACOS_PREFLIGHT_SCRIPT = '/usr/local/libexec/deploy-rb-preflight'

    MACOS_PREFLIGHT_COMMANDS = [
      "test -e #{MACOS_PREFLIGHT_SCRIPT} || exit 0",
      "if [ \"$(stat -f %u #{MACOS_PREFLIGHT_SCRIPT})\" != 0 ] || [ -n \"$(find #{MACOS_PREFLIGHT_SCRIPT} -perm -022)\" ]; then echo '#{MACOS_PREFLIGHT_SCRIPT} must be owned by root and writable by root only' >&2; exit 1; fi",
      "exec #{MACOS_PREFLIGHT_SCRIPT}"
    ].freeze

    MACOS_INIT_HISTORY = '/usr/local/aws/ec2-macos-init/instances/%<instance_id>s/history.json'
    MACOS_INIT_LOG = '/var/log/amazon/ec2/ec2-macos-init.log'
    MACOS_INIT_CHECK_EVERY = 6
    ROOT_VOLUME_TIMEOUT = 3600
    MACOS_BOOTSTRAP_TIMEOUT = 7200
    ROOT_VOLUME_FAILURE_STATES = %w[failing failed failed-detached].freeze

    public_constant :MACOS_INSTANCE, :MACOS_CODEDEPLOY_APPLICATION, :MACOS_IMAGE_OWNER, :MACOS_IMAGE_MAJOR, :MACOS_ROOT_IMAGE_TAG, :MACOS_PREFLIGHT_SCRIPT, :MACOS_PREFLIGHT_COMMANDS, :MACOS_INIT_HISTORY, :MACOS_INIT_LOG, :MACOS_INIT_CHECK_EVERY, :ROOT_VOLUME_TIMEOUT, :MACOS_BOOTSTRAP_TIMEOUT, :ROOT_VOLUME_FAILURE_STATES

    module Images
      private

      def describe_instance(client, instance_id)
        response = with_network_retries("describing #{instance_id}") { client.describe_instances({ instance_ids: [instance_id] }) }
        response.reservations.first.instances.first
      end

      def current_root_image(instance)
        tag = instance.tags.to_a.find { |candidate| candidate.key == MACOS_ROOT_IMAGE_TAG }
        tag&.value || instance.image_id
      end

      def running_macos_major(instance_id)
        filters = [{ key: 'InstanceIds', values: [instance_id] }]
        info = with_network_retries("reading the macOS version of #{instance_id}") { Aws::SSM::Client.new.describe_instance_information({ filters: filters }).instance_information_list.first }
        info&.platform_version.to_s[/\A\d+/]
      end

      def image_macos_major(client, image_id)
        response = with_network_retries("describing #{image_id}") { client.describe_images({ image_ids: [image_id] }) }
        response.images.first&.name.to_s[MACOS_IMAGE_MAJOR, :major]
      end

      def latest_macos_image(client, instance)
        current = current_root_image(instance)
        major = running_macos_major(instance.instance_id) || image_macos_major(client, current)
        raise(PreflightError, "Cannot tell the macOS version of #{instance.instance_id} (not in SSM, and #{current} is not a known macOS AMI): pass --ami") if major.nil?

        filters = [{ name: 'name', values: ["amzn-ec2-macos-#{major}.*"] }, { name: 'architecture', values: [instance.architecture] }, { name: 'state', values: ['available'] }]
        response = with_network_retries("listing the macOS #{major} AMIs") { client.describe_images({ owners: [MACOS_IMAGE_OWNER], filters: filters }) }
        response.images.max_by(&:creation_date)&.image_id || current
      end

      def root_volume_id(instance)
        root = instance.block_device_mappings.find { |mapping| mapping.device_name == instance.root_device_name }
        root&.ebs&.volume_id
      end

      def record_root_image(client, instance_id, image_id)
        with_network_retries("tagging #{instance_id} with #{MACOS_ROOT_IMAGE_TAG}") { client.create_tags({ resources: [instance_id], tags: [{ key: MACOS_ROOT_IMAGE_TAG, value: image_id }] }) }
      rescue Aws::EC2::Errors::ServiceError => e
        log_warn("Could not tag #{instance_id} with #{MACOS_ROOT_IMAGE_TAG}=#{image_id} (#{e.message}): the next run may replace its root volume again.")
      end
    end

    module Bootstrap
      private

      def user_data_completed_at(client, instance_id)
        filters = [{ name: 'resource-id', values: [instance_id] }, { name: 'key', values: [USER_DATA_TAG] }]
        response = with_network_retries("reading the #{USER_DATA_TAG} tag of #{instance_id}") { client.describe_tags({ filters: filters }) }
        tag = response.flat_map(&:tags).first
        Time.iso8601(tag.value) if tag
      rescue ArgumentError
        nil
      end

      def bootstrap_completed?(client, instance_id, since)
        completed = user_data_completed_at(client, instance_id)
        !completed.nil? && completed > since
      end

      def macos_init_finished_at(ssm, instance_id)
        history = Shellwords.escape(format(MACOS_INIT_HISTORY, instance_id: instance_id))
        invocation = run_standalone_command(ssm, instance_id, ["test -f #{history} || exit 0", "stat -f %m #{history}", "grep -E 'exit status|err:' #{Shellwords.escape(MACOS_INIT_LOG)} | tail -3"], 'deploy.rb: check ec2-macos-init')
        lines = invocation.standard_output_content.to_s.lines.map(&:strip)
        finished = lines.first.to_s.match?(/\A\d+\z/) ? Time.at(Integer(lines.first, 10)) : nil
        [finished, lines.drop(1).join(' ')]
      rescue Aws::SSM::Errors::ServiceError, RuntimeError
        [nil, '']
      end

      def check_macos_init(client, ssm, instance_id, since)
        finished, errors = macos_init_finished_at(ssm, instance_id)
        return unless finished && finished > since
        return if bootstrap_completed?(client, instance_id, since)

        raise("The bootstrap of #{instance_id} failed: ec2-macos-init finished at #{finished.utc.iso8601} without a new #{USER_DATA_TAG} tag (#{errors.empty? ? "see #{MACOS_INIT_LOG}" : errors})")
      end

      def wait_for_bootstrap(client, instance_id, since)
        deadline = Time.now + MACOS_BOOTSTRAP_TIMEOUT
        wait_for_ssm_online(instance_id, since, deadline)
        ssm = Aws::SSM::Client.new

        attempt = 0

        loop do
          return if bootstrap_completed?(client, instance_id, since)

          attempt += 1
          check_macos_init(client, ssm, instance_id, since) if (attempt % MACOS_INIT_CHECK_EVERY).zero?
          raise("Timed out waiting for the bootstrap of #{instance_id} to set a new #{USER_DATA_TAG} tag") if Time.now > deadline

          sleep(AMI_POLL_INTERVAL)
        end
      end
    end

    module Swap
      private

      def wait_for_root_volume_task(client, task_id, deadline)
        loop do
          response = with_network_retries("waiting for #{task_id}", deadline: deadline) { client.describe_replace_root_volume_tasks({ replace_root_volume_task_ids: [task_id] }) }
          task = response.replace_root_volume_tasks.first
          return if task&.task_state == 'succeeded'
          raise("Root volume replacement #{task_id} is #{task.task_state}") if ROOT_VOLUME_FAILURE_STATES.include?(task&.task_state)
          raise("Timed out waiting for root volume replacement #{task_id}") if Time.now > deadline

          sleep(AMI_POLL_INTERVAL)
        end
      end

      def replace_root(client, instance_id, source, delete_replaced: false)
        deadline = Time.now + ROOT_VOLUME_TIMEOUT
        request = { instance_id: instance_id, delete_replaced_root_volume: delete_replaced, client_token: SecureRandom.uuid }.merge(source)
        response = with_network_retries("replacing the root volume of #{instance_id}", deadline: deadline) { client.create_replace_root_volume_task(request) }
        task = response.replace_root_volume_task
        log("Root volume replacement #{task.replace_root_volume_task_id} started.")
        wait_for_root_volume_task(client, task.replace_root_volume_task_id, deadline)
      end

      def roll_back_root_volume(client, standalone, plan, error)
        instance_id, name = standalone
        old_volume = plan[:old_volume]
        log_warn("Root volume replacement failed: #{error.message}")
        notify(:rollback_started, error: error.message)

        begin
          replace_root(client, instance_id, { volume_id: old_volume }, delete_replaced: true)
          replaced = Time.now
          wait_for_ssm_online(instance_id, replaced, replaced + ROOT_VOLUME_TIMEOUT)
        rescue StandardError => e
          notify(:rollback_failed, error: error.message, rollback_error: e.message)
          raise(DeployErrors::NeedsHuman, "Root volume replacement failed (#{error.message}) and so did putting #{old_volume} back on #{name} (#{e.message}): check the instance.")
        end

        record_root_image(client, instance_id, plan[:current])
        notify(:rollback_done, error: error.message)
        raise(DeployErrors::RolledBack, "Root volume replacement failed and #{name} is back on its previous root volume #{old_volume}: #{error.message}")
      end

      def with_root_volume_rollback(client, standalone, plan, options)
        yield
      rescue StandardError => e
        raise if options[:'skip-rollback']

        roll_back_root_volume(client, standalone, plan, e)
      end

      def delete_replaced_volume(client, volume_id)
        with_network_retries("deleting #{volume_id}") { client.delete_volume({ volume_id: volume_id }) }
        log("Deleted the previous root volume #{volume_id}.")
      rescue Aws::EC2::Errors::ServiceError => e
        log_warn("Could not delete the previous root volume #{volume_id} (#{e.message}): delete it once it is no longer needed.")
      end

      def plan_root_volume(client, standalone, options)
        instance_id, name = standalone
        instance = describe_instance(client, instance_id)
        raise(PreflightError, "#{name} is #{instance.state.name}: start it before replacing its root volume") unless instance.state.name == 'running'

        old_volume = root_volume_id(instance)
        raise(PreflightError, "#{name} has no EBS root volume to replace") if old_volume.nil?

        { current: current_root_image(instance), image_id: requested_amis(options, [MACOS_INSTANCE])[MACOS_INSTANCE] || latest_macos_image(client, instance), old_volume: old_volume }
      end

      def run_root_volume_preflight(standalone)
        instance_id, name = standalone
        invocation = run_standalone_command(Aws::SSM::Client.new, instance_id, MACOS_PREFLIGHT_COMMANDS, 'deploy.rb: check before the root volume replacement')
        return if invocation.status == 'Success'

        raise(PreflightError, "#{MACOS_PREFLIGHT_SCRIPT} failed on #{name} (#{invocation.status}, #{invocation.response_code}): #{invocation.standard_error_content.to_s.strip.lines.last(3).join.strip}")
      end

      def swap_root_volume(client, standalone, plan, previous, options)
        instance_id, name = standalone
        log("Replacing the root volume #{plan[:old_volume]} of #{name} with #{plan[:image_id]}...")
        started = Time.now
        replace_root(client, instance_id, { image_id: plan[:image_id] })

        with_root_volume_rollback(client, standalone, plan, options) do
          log("Waiting for the bootstrap of #{name}...")
          wait_for_bootstrap(client, instance_id, started)
          redeploy_latest(standalone, AmiJob.new(MACOS_INSTANCE, name, redeployment: previous))
        end
      end

      def replace_root_volume(options)
        client = Aws::EC2::Client.new
        standalone = find_standalone_instance(Aws::EC2::Resource.new, options)
        plan = plan_root_volume(client, standalone, options)
        return log("#{standalone.last} already runs #{plan[:image_id]}: nothing to replace.") if plan[:current] == plan[:image_id]

        check_for_other_deploys([MACOS_CODEDEPLOY_APPLICATION], { MACOS_CODEDEPLOY_APPLICATION => standalone }, nil, options)
        previous = find_redeployment({ codedeploy: Aws::CodeDeploy::Client.new, ec2: client }, MACOS_CODEDEPLOY_APPLICATION, standalone, options)
        run_root_volume_preflight(standalone)
        return log("DRY RUN: a real run would replace the root volume #{plan[:old_volume]} of #{standalone.last} (#{plan[:current]}) with #{plan[:image_id]}, wait for its bootstrap, then redeploy #{previous&.deployment_id || 'the latest deployment'}.") if dry_run?(options)

        swap_root_volume(client, standalone, plan, previous, options)
        record_root_image(client, standalone.first, plan[:image_id])
        delete_replaced_volume(client, plan[:old_volume])
        notify(:deploy_succeeded)
      end
    end

    include Images
    include Bootstrap
    include Swap
  end
end
