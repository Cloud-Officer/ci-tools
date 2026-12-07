# frozen_string_literal: true

module Deploy
  module Standalone
    READY_POLL_INTERVAL = 5
    READY_MAX_POLL_ATTEMPTS = 720
    USER_DATA_TAG = 'UserDataCompleted'
    CODEDEPLOY_LOG = '/opt/codedeploy-agent/deployment-root/deployment-logs/codedeploy-agent-deployments.log'
    DEFAULT_LOG_MARKER = 'Validate service end.'
    CODEDEPLOY_POLL_INTERVAL = 10
    CODEDEPLOY_TIMEOUT = 3600
    CODEDEPLOY_LOOKBACK = 50
    CODEDEPLOY_BATCH_SIZE = 25
    DEPLOYMENT_FAILURE_STATUSES = %w[Failed Stopped].freeze
    RESIZE_TIMEOUT = 900
    PATCH_TIMEOUT = 1800
    PATCH_POLL_ATTEMPTS = 180
    REBOOT_REQUIRED_CODE = 100

    PATCH_COMMANDS = [
      'export DEBIAN_FRONTEND=noninteractive',
      'systemctl start apt-daily.service apt-daily-upgrade.service || true',
      'apt-get -o DPkg::Lock::Timeout=600 update',
      'unattended-upgrade -v',
      'cat /proc/sys/kernel/random/boot_id',
      "test ! -f /var/run/reboot-required || exit #{REBOOT_REQUIRED_CODE}"
    ].freeze

    READY_COMMANDS = ['cat /proc/sys/kernel/random/boot_id', 'service codedeploy-agent status >/dev/null'].freeze
    TAG_REMOVAL_CHECKS = 6
    TAG_REMOVAL_INTERVAL = 5

    public_constant :READY_POLL_INTERVAL, :READY_MAX_POLL_ATTEMPTS, :USER_DATA_TAG, :CODEDEPLOY_LOG, :DEFAULT_LOG_MARKER, :CODEDEPLOY_POLL_INTERVAL, :CODEDEPLOY_TIMEOUT, :CODEDEPLOY_LOOKBACK, :CODEDEPLOY_BATCH_SIZE, :DEPLOYMENT_FAILURE_STATUSES, :RESIZE_TIMEOUT, :PATCH_TIMEOUT, :PATCH_POLL_ATTEMPTS, :REBOOT_REQUIRED_CODE, :PATCH_COMMANDS, :READY_COMMANDS, :TAG_REMOVAL_CHECKS, :TAG_REMOVAL_INTERVAL

    module Readiness
      private

      def log_marker_for(config, profile, instance)
        scope = [config.dig('profiles', profile, 'codedeploy', instance), config['codedeploy']].find { |candidate| candidate.is_a?(Hash) && candidate.key?('log_marker') }
        return DEFAULT_LOG_MARKER if scope.nil?

        scope['log_marker'] || nil
      rescue TypeError
        raise(PreflightError, 'The profiles section of the deploy config is malformed.')
      end

      def describe_standalones(client, standalones)
        client.describe_instances({ instance_ids: standalones.values.map(&:first) }).flat_map(&:reservations).flat_map(&:instances).to_h { |instance| [instance.instance_id, instance] }
      end

      def running_standalones(client, standalones)
        states = describe_standalones(client, standalones).transform_values { |instance| instance.state.name }
        running, stopped = standalones.partition { |_name, (instance_id, _instance_name)| states[instance_id] == 'running' }
                                      .map(&:to_h)
        stopped.each_value { |(_instance_id, instance_name)| log_warn("#{instance_name} is not running: skipping its readiness and CodeDeploy checks.") }
        running
      end

      def unready_standalones(client, standalones)
        filters = [{ name: 'resource-id', values: standalones.values.map(&:first) }, { name: 'key', values: [USER_DATA_TAG] }]
        tagged = client.describe_tags({ filters: filters }).flat_map { |page| page.tags.map(&:resource_id) }
        standalones.reject { |_name, (instance_id, _instance_name)| tagged.include?(instance_id) }
      end

      def wait_for_unready?(names)
        return true unless interactive?

        notify(:question, kind: 'standalones_not_ready', names: names)
        print("Wait for #{names.join(', ')}? [Y/n] ")
        answer = read_answer
        answer.empty? || YES_ANSWERS.include?(answer)
      end

      def wait_for_standalones(client, standalones, options)
        unready = unready_standalones(client, standalones)
        return if unready.empty?

        names = unready.values.map(&:last)
        log_warn("No #{USER_DATA_TAG} tag on #{names.join(', ')}: user data may still be running.")
        return log_warn('DRY RUN: a real run would ask whether to wait, and wait without a terminal.') if dry_run?(options)
        return log('Continuing without waiting.') unless options[:'reset-instances'] || wait_for_unready?(names)

        poll_until(description: "waiting for #{USER_DATA_TAG} on #{names.join(', ')}", max_attempts: READY_MAX_POLL_ATTEMPTS, interval: READY_POLL_INTERVAL) do
          unready = unready_standalones(client, unready)
          unready.empty?
        end
      end

      def codedeploy_check_commands(marker)
        commands = ["f=#{Shellwords.escape(CODEDEPLOY_LOG)}", 'test -f "$f" || { echo "$f does not exist"; exit 2; }', 'tail "$f"']
        marker ? commands + ["tail \"$f\" | grep -qF -- #{Shellwords.escape(marker)} || exit 3"] : commands
      end

      def codedeploy_failure_reason(invocation, marker)
        case invocation.response_code
        when 2 then "#{CODEDEPLOY_LOG} does not exist"
        when 3 then "no '#{marker}' in the last lines of the CodeDeploy log"
        else "SSM command #{invocation.status} (#{invocation.response_code}): #{invocation.standard_error_content}"
        end
      end

      def codedeploy_log_failures(ssm, marker, standalones)
        command = ssm.send_command({ instance_ids: standalones.values.map(&:first), document_name: 'AWS-RunShellScript', comment: 'deploy.rb: check CodeDeploy log before AMI', parameters: { commands: codedeploy_check_commands(marker) } })

        standalones.values.filter_map do |instance_id, instance_name|
          invocation = wait_for_command_invocation(ssm, command.command.command_id, instance_id)
          "#{instance_name}: #{codedeploy_failure_reason(invocation, marker)}" unless invocation.status == 'Success'
        end
      rescue Aws::SSM::Errors::InvalidInstanceId => e
        standalones.values.map { |_instance_id, instance_name| "#{instance_name}: SSM cannot reach it (#{e.message})" }
      end

      def verify_codedeploy_logs(standalones, options)
        config = deploy_config
        ssm = Aws::SSM::Client.new
        by_marker = standalones.group_by { |name, _standalone| log_marker_for(config, options[:profile], name) }
        failures = by_marker.flat_map { |marker, group| codedeploy_log_failures(ssm, marker, group.to_h) }
        stop_or_report(options, "CodeDeploy check failed, no AMI created:\n#{failures.join("\n")}") unless failures.empty?
      end

      def check_standalones(standalones, options)
        return if standalones.empty?

        client = Aws::EC2::Client.new
        running = running_standalones(client, standalones)
        return if running.empty?

        wait_for_standalones(client, running, options)
        verify_codedeploy_logs(running, options) unless options[:'redeploy-latest']
      end
    end

    module Targets
      private

      def codedeploy_group_for(environment)
        environment.tr('0-9', '')
      end

      def name_tag(instance)
        instance.tags.find { |tag| tag.key == 'Name' }
                &.value.to_s
      end

      def ec2_filter_for(tag_filter)
        case tag_filter.type
        when 'KEY_ONLY' then { name: 'tag-key', values: [tag_filter.key] }
        when 'VALUE_ONLY' then { name: 'tag-value', values: [tag_filter.value] }
        else { name: "tag:#{tag_filter.key}", values: [tag_filter.value] }
        end
      end

      def instances_matching(client, tag_filters)
        state_filter = { name: 'instance-state-name', values: %w[pending running stopping stopped] }
        ids =
          tag_filters.flat_map do |tag_filter|
            instances = client.describe_instances({ filters: [ec2_filter_for(tag_filter), state_filter] }).flat_map(&:reservations).flat_map(&:instances)
            instances.map(&:instance_id)
          end
        ids.uniq
      end

      def target_tag_groups(info)
        tag_set = Array(info.ec2_tag_set&.ec2_tag_set_list).reject(&:empty?)
        tag_filters = info.ec2_tag_filters.to_a
        tag_filters.empty? ? tag_set : [tag_filters]
      end

      def deployment_group_targets(client, tag_groups)
        tag_groups.map { |tag_filters| instances_matching(client, tag_filters) }
                  .reduce(:&).sort
      end

      def tag_matches_filter?(tag, filter)
        case filter.type
        when 'KEY_ONLY' then tag.key == filter.key
        when 'VALUE_ONLY' then File.fnmatch?(filter.value.to_s, tag.value.to_s)
        else tag.key == filter.key && File.fnmatch?(filter.value.to_s, tag.value.to_s)
        end
      end

      def extra_targets(client, instance_ids, tag_groups)
        filters = tag_groups.flatten
        instances = client.describe_instances({ instance_ids: instance_ids }).flat_map(&:reservations).flat_map(&:instances)

        instances.to_h do |instance|
          tags = instance.tags.select { |tag| filters.any? { |filter| tag_matches_filter?(tag, filter) } }
          [instance.instance_id, { name: name_tag(instance), tags: tags.map { |tag| { key: tag.key, value: tag.value } } }]
        end
      end

      def resolve_extra_targets(client, tag_groups, extra_ids, problem, options)
        extras = extra_targets(client, extra_ids, tag_groups)
        others = extras.values.map { |extra| extra[:name] }
        others = others.grep(/-standalone\z/)
        return stop_or_report(options, "#{problem}: #{others.join(', ')} is another environment's standalone instance") unless others.empty?

        confirm_extra_targets(problem, extras, options) == :remove ? extras : nil
      end

      def check_deployment_group_targets(clients, application, group, standalone, options)
        instance_id, name = standalone
        label = "#{application}/#{group}"
        info = clients[:codedeploy].get_deployment_group({ application_name: application, deployment_group_name: group }).deployment_group_info
        return stop_or_report(options, "#{label} targets auto scaling groups, not supported by --redeploy-latest") unless info.auto_scaling_groups.to_a.empty?

        tag_groups = target_tag_groups(info)
        return stop_or_report(options, "#{label} has no EC2 tag filters") if tag_groups.empty?

        targets = deployment_group_targets(clients[:ec2], tag_groups)
        return if targets == [instance_id]

        problem = "#{label} would deploy to #{targets.join(', ')}, expected only #{name} (#{instance_id})"
        return stop_or_report(options, problem) unless targets.include?(instance_id)

        to_clean = resolve_extra_targets(clients[:ec2], tag_groups, targets - [instance_id], problem, options)
        return if to_clean.nil?

        remove_codedeploy_tags(clients[:ec2], to_clean)
        wait_for_only_target(clients[:ec2], tag_groups, instance_id, label)
      end
    end

    module ExtraTargets
      private

      def describe_extra_targets(extras)
        extras.map { |instance_id, extra| "#{extra[:name].empty? ? 'unnamed' : extra[:name]} (#{instance_id})" }
      end

      def describe_tags(tags)
        tags.map { |tag| "#{tag[:key]}=#{tag[:value]}" }
            .join(', ')
      end

      def read_extra_targets_choice(problem)
        print('Your choice? [1/2/3] (Enter cancels) ')

        case read_answer
        when '1' then :continue
        when '2' then :remove
        else raise(PreflightError, "#{problem}, aborted.")
        end
      end

      def confirm_extra_targets(problem, extras, options)
        log_warn("WARNING: #{problem}")

        if dry_run?(options)
          log_warn('DRY RUN: a real run would ask whether to continue, remove their CodeDeploy tags or cancel, and stop without a terminal.')
          return :continue
        end

        raise(PreflightError, problem) unless interactive?

        notify(:question, kind: 'extra_codedeploy_targets', group: problem[/\A\S+/])
        names = describe_extra_targets(extras).join(', ')
        log("  1) Continue: the redeploy also reaches #{names}")
        tags = extras.values.flat_map { |extra| extra[:tags] }
        tags.uniq!
        log("  2) Remove #{describe_tags(tags)} from #{names}, then continue")
        log('  3) Cancel')
        read_extra_targets_choice(problem)
      end

      def remove_codedeploy_tags(client, extras)
        extras.each do |instance_id, extra|
          raise(PreflightError, "No CodeDeploy tag to remove found on #{instance_id}.") if extra[:tags].empty?

          log("Removing #{describe_tags(extra[:tags])} from #{instance_id}...")
          with_network_retries("removing the CodeDeploy tags of #{instance_id}") { client.delete_tags({ resources: [instance_id], tags: extra[:tags] }) }
        end
      end

      def wait_for_only_target(client, tag_groups, instance_id, label)
        targets = []

        TAG_REMOVAL_CHECKS.times do
          targets = deployment_group_targets(client, tag_groups)
          return log("#{label} now targets only #{instance_id}.") if targets == [instance_id]

          sleep(TAG_REMOVAL_INTERVAL)
        end

        raise(PreflightError, "#{label} still targets #{targets.join(', ')} after removing the tags.")
      end
    end

    module Redeploy
      private

      def deployment_instance_ids(codedeploy, deployment_id)
        codedeploy.list_deployment_instances({ deployment_id: deployment_id }).flat_map(&:instances_list)
      rescue Aws::CodeDeploy::Errors::DeploymentNotStartedException
        []
      end

      def fetch_deployments(codedeploy, ids)
        ids.each_slice(CODEDEPLOY_BATCH_SIZE).flat_map { |slice| codedeploy.batch_get_deployments({ deployment_ids: slice }).deployments_info }
      end

      def find_latest_successful_deployment(codedeploy, application, group, options)
        ids = codedeploy.list_deployments({ application_name: application, deployment_group_name: group, include_only_statuses: ['Succeeded'] }).deployments.first(CODEDEPLOY_LOOKBACK)
        latest = fetch_deployments(codedeploy, ids).select { |info| info.creator == 'user' }
                                                   .max_by(&:create_time)
        return latest unless latest.nil?

        stop_or_report(options, "No successful user-triggered #{application}/#{group} deployment in the last #{CODEDEPLOY_LOOKBACK}")
      end

      def find_redeployment(clients, name, standalone, options)
        group = codedeploy_group_for(options[:environment])
        check_deployment_group_targets(clients, name, group, standalone, options)
        previous = find_latest_successful_deployment(clients[:codedeploy], name, group, options)
        log("Will redeploy #{previous.deployment_id} on #{standalone.last}.") if previous
        previous
      rescue Aws::CodeDeploy::Errors::ApplicationDoesNotExistException, Aws::CodeDeploy::Errors::DeploymentGroupDoesNotExistException => e
        stop_or_report(options, "#{name}/#{group}: #{e.message}")
      end

      def find_redeployments(standalones, options)
        clients = { codedeploy: Aws::CodeDeploy::Client.new, ec2: Aws::EC2::Client.new }
        standalones.to_h { |name, standalone| [name, find_redeployment(clients, name, standalone, options)] }
                   .compact
      end

      def standalone_environment(instance, standalone_name)
        standalone_name.delete_prefix("#{instance}-").delete_suffix('-standalone')
      end

      def find_started_deployment(codedeploy, deployment)
        window = { start: Time.now - 3600, end: Time.now + 300 }
        ids = codedeploy.list_deployments({ application_name: deployment[:application_name], deployment_group_name: deployment[:deployment_group_name], create_time_range: window }).deployments
        fetch_deployments(codedeploy, ids).find { |info| info.description == deployment[:description] }
                                          &.deployment_id
      end

      def start_deployment(codedeploy, deployment)
        with_network_retries("starting CodeDeploy for #{deployment[:application_name]}") do
          find_started_deployment(codedeploy, deployment) || codedeploy.create_deployment(deployment).deployment_id
        rescue Aws::CodeDeploy::Errors::ServiceError => e
          raise if transient_error?(e)

          find_started_deployment(codedeploy, deployment) || raise
        end
      end

      def wait_for_deployment(codedeploy, deployment_id)
        deadline = Time.now + CODEDEPLOY_TIMEOUT

        loop do
          info = with_network_retries("waiting for CodeDeploy #{deployment_id}", deadline: deadline) { codedeploy.get_deployment({ deployment_id: deployment_id }).deployment_info }
          return if info.status == 'Succeeded'
          raise("CodeDeploy #{deployment_id} is #{info.status}: #{info.error_information&.message}") if DEPLOYMENT_FAILURE_STATUSES.include?(info.status)
          raise("Timed out waiting for CodeDeploy #{deployment_id}") if Time.now > deadline

          sleep(CODEDEPLOY_POLL_INTERVAL)
        end
      end

      def redeploy_latest(standalone, job)
        previous = job.redeployment
        wait_for_environment_stacks(standalone_environment(job.instance, standalone.last)) { |busy| job.update(state: 'waiting', name: "for #{describe_stack_states(busy)}") }
        codedeploy = Aws::CodeDeploy::Client.new
        deployment = {
          application_name: previous.application_name,
          deployment_group_name: previous.deployment_group_name,
          revision: previous.revision.to_h,
          description: "deploy.rb --redeploy-latest: redeploy #{previous.deployment_id} (run #{SecureRandom.hex(6)})",
          file_exists_behavior: previous.file_exists_behavior
        }
        deployment_id = start_deployment(codedeploy, deployment.compact)
        job.update(state: 'deploying', name: deployment_id)
        wait_for_deployment(codedeploy, deployment_id)
      end

      def redeploy_and_check(standalone, job)
        redeploy_latest(standalone, job)
        job.update(state: 'checking', name: standalone.last)
        failures = codedeploy_log_failures(Aws::SSM::Client.new, job.log_marker, { job.instance => standalone })
        raise("CodeDeploy check failed: #{failures.join('; ')}") unless failures.empty?
      end
    end

    module Instance
      private

      def find_standalone_instance(ec2, options)
        log("Searching for #{options[:instance]} standalone instance...")
        pattern = /\A#{Regexp.escape(options[:instance])}-#{environment_pattern(options[:environment])}-standalone\z/
        matches = {}

        ec2.instances.each do |instance|
          next unless %w[running stopped].include?(instance.data.state.name)

          instance.tags.each { |tag| matches[tag.value] = instance.id if tag.key == 'Name' && tag.value.match?(pattern) }
        end

        name, instance_id = single_match!(matches, 'standalone instance')
        log("Standalone instance #{name} found with id #{instance_id}.")
        [instance_id, name]
      end

      def wait_for_instance_state(client, instance_id, wanted, deadline)
        loop do
          state = with_network_retries("waiting for #{instance_id}", deadline: deadline) { client.describe_instances({ instance_ids: [instance_id] }).reservations.first.instances.first.state.name }
          return if state == wanted
          raise("Timed out waiting for #{instance_id} to be #{wanted} (it is #{state})") if Time.now > deadline

          sleep(AMI_POLL_INTERVAL)
        end
      end

      def wait_for_ssm_online(instance_id, since, deadline)
        ssm = Aws::SSM::Client.new
        filters = [{ key: 'InstanceIds', values: [instance_id] }]

        loop do
          info = with_network_retries("waiting for #{instance_id} in SSM", deadline: deadline) { ssm.describe_instance_information({ filters: filters }).instance_information_list.first }
          return if info&.ping_status == 'Online' && info.last_ping_date_time && info.last_ping_date_time > since
          raise("Timed out waiting for #{instance_id} to be back online in SSM") if Time.now > deadline

          sleep(AMI_POLL_INTERVAL)
        end
      end

      def stop_instance(client, instance_id, deadline)
        with_network_retries("stopping #{instance_id}", deadline: deadline) { client.stop_instances({ instance_ids: [instance_id] }) }
      rescue Aws::EC2::Errors::IncorrectInstanceState
        raise if Time.now > deadline

        sleep(AMI_POLL_INTERVAL)
        retry
      end

      def resize_instance(instance_id, type, start:)
        client = Aws::EC2::Client.new
        deadline = Time.now + RESIZE_TIMEOUT
        stop_instance(client, instance_id, deadline)
        wait_for_instance_state(client, instance_id, 'stopped', deadline)
        with_network_retries("resizing #{instance_id}", deadline: deadline) { client.modify_instance_attribute({ instance_id: instance_id, instance_type: { value: type } }) }
        return unless start

        started = Time.now
        deadline = started + RESIZE_TIMEOUT
        with_network_retries("starting #{instance_id}", deadline: deadline) { client.start_instances({ instance_ids: [instance_id] }) }
        wait_for_instance_state(client, instance_id, 'running', deadline)
        wait_for_ssm_online(instance_id, started, deadline)
      end

      def run_standalone_command(ssm, instance_id, commands, comment, **wait)
        sent = with_network_retries("sending '#{comment}' to #{instance_id}") { ssm.send_command({ instance_ids: [instance_id], document_name: 'AWS-RunShellScript', comment: comment, parameters: { commands: commands } }) }
        wait_for_command_invocation(ssm, sent.command.command_id, instance_id, **wait)
      end

      def boot_id(invocation)
        invocation.standard_output_content.to_s.lines.map(&:strip).grep(/\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/).last
      end
    end

    module Patch
      private

      def install_updates(ssm, instance_id)
        invocation = run_standalone_command(ssm, instance_id, PATCH_COMMANDS, 'deploy.rb: install the pending updates before the AMI', max_attempts: PATCH_POLL_ATTEMPTS, interval: AMI_POLL_INTERVAL)
        return [boot_id(invocation), false] if invocation.status == 'Success'
        return [boot_id(invocation), true] if invocation.response_code == REBOOT_REQUIRED_CODE

        raise("Updating #{instance_id} failed (#{invocation.status}, #{invocation.response_code}): #{invocation.standard_error_content.to_s.strip.lines.last(3).join.strip}")
      end

      def rebooted_and_ready?(ssm, instance_id, previous_boot)
        invocation = run_standalone_command(ssm, instance_id, READY_COMMANDS, 'deploy.rb: wait for the reboot and the CodeDeploy agent')
        invocation.status == 'Success' && boot_id(invocation) != previous_boot
      rescue Aws::SSM::Errors::InvalidInstanceId, RuntimeError
        false
      end

      def reboot_standalone(ssm, instance_id, previous_boot)
        client = Aws::EC2::Client.new
        started = Time.now
        deadline = started + PATCH_TIMEOUT
        with_network_retries("rebooting #{instance_id}", deadline: deadline) { client.reboot_instances({ instance_ids: [instance_id] }) }
        wait_for_instance_state(client, instance_id, 'running', deadline)
        wait_for_ssm_online(instance_id, started, deadline)

        until rebooted_and_ready?(ssm, instance_id, previous_boot)
          raise("Timed out waiting for #{instance_id} to come back from its reboot with the CodeDeploy agent running") if Time.now > deadline

          sleep(AMI_POLL_INTERVAL)
        end
      end

      def patch_standalone(standalone, job)
        instance_id, name = standalone
        ssm = Aws::SSM::Client.new
        job.update(state: 'patching', name: name)
        previous_boot, reboot = install_updates(ssm, instance_id)
        return log("#{name} is up to date, no reboot needed.") unless reboot

        job.update(state: 'rebooting', name: name)
        log("#{name} needs a reboot for its updates...")
        reboot_standalone(ssm, instance_id, previous_boot)
        job.update(name: name)
      end
    end

    module Chores
      private

      def resize_standalone(standalone, job)
        instance_id, name = standalone
        job.update(state: 'resizing', name: "#{name} to #{job.resize[:to]}", resized: true)
        resize_instance(instance_id, job.resize[:to], start: true)
        job.update(name: name)
      end

      def manual_resize_commands(instance_id, resize)
        profile = aws_profile_arguments
        commands = [%w[aws ec2 stop-instances] + profile + ['--instance-ids', instance_id], %w[aws ec2 modify-instance-attribute] + profile + ['--instance-id', instance_id, '--instance-type', resize[:from]]]
        commands << (%w[aws ec2 start-instances] + profile + ['--instance-ids', instance_id]) if resize[:running]
        commands.map { |command| Shellwords.join(command) }
                .join('; ')
      end

      def restore_problem(standalone, resize)
        instance_id, name = standalone
        resize_instance(instance_id, resize[:from], start: resize[:running])
        nil
      rescue StandardError => e
        problem = "Could not put #{name} back to #{resize[:from]} (#{e.message}). Restore it by hand: #{manual_resize_commands(instance_id, resize)}"
        log_warn(problem)
        problem
      end

      def restore_standalone_size(standalone, job)
        fields = job.snapshot
        return unless fields[:resized]

        job.update(state: 'restoring', name: "#{standalone.last} to #{job.resize[:from]}")
        problem = restore_problem(standalone, job.resize)
        outcome = problem ? { error: [fields[:error], problem].compact.join('; ') } : { resized: false }
        job.update(state: fields[:state], name: fields[:name], **outcome)
      end

      def plan_resize(name, current, type, architectures, options)
        return log("#{name} is already #{type}.") if current.instance_type == type
        return stop_or_report(options, "#{name} is #{current.architecture}, #{type} is #{architectures.join('/')}") unless architectures.include?(current.architecture)

        log("Will resize #{name} from #{current.instance_type} to #{type}, then back.")
        { from: current.instance_type, to: type, running: current.state.name == 'running' }
      end

      def plan_resizes(standalones, options)
        type = options[:resize]
        return {} if type.nil?

        client = Aws::EC2::Client.new
        architectures = client.describe_instance_types({ instance_types: [type] }).instance_types.first&.processor_info&.supported_architectures

        if architectures.nil?
          stop_or_report(options, "--resize #{type}: no such instance type")
          return {}
        end

        instances = describe_standalones(client, standalones)
        standalones.to_h { |name, (instance_id, standalone_name)| [name, plan_resize(standalone_name, instances[instance_id], type, architectures, options)] }
                   .compact
      rescue Aws::EC2::Errors::InvalidInstanceType => e
        stop_or_report(options, "--resize #{type}: #{e.message}")
        {}
      end

      def refuse_stopped_redeploys(standalones, resizes, options, flag = '--redeploy-latest')
        candidates = standalones.except(*resizes.keys)
        return if candidates.empty?

        instances = describe_standalones(Aws::EC2::Client.new, candidates)
        stopped = candidates.values.reject { |instance_id, _name| instances[instance_id].state.name == 'running' }
        stop_or_report(options, "#{flag} needs a running instance: start #{stopped.map(&:last).join(', ')}, or add --resize") unless stopped.empty?
      end

      def plan_redeployments(standalones, resizes, options)
        refuse_stopped_redeploys(standalones, resizes, options)
        check_environment_stacks(standalones, options)
        find_redeployments(standalones, options)
      end

      def plan_standalone_chores(standalones, options)
        patch = options[:'patch-standalone'] == true
        return {} unless options[:resize] || options[:'redeploy-latest'] || patch
        return log_warn('--resize, --patch-standalone and --redeploy-latest only apply to the AMIs this run builds: nothing to do.') || {} if standalones.empty?

        resizes = plan_resizes(standalones, options)
        refuse_stopped_redeploys(standalones, resizes, options, '--patch-standalone') if patch && !options[:'redeploy-latest']
        redeployments = options[:'redeploy-latest'] ? plan_redeployments(standalones, resizes, options) : {}
        config = deploy_config
        standalones.keys.to_h { |name| [name, { resize: resizes[name], patch: patch, redeployment: redeployments[name], log_marker: log_marker_for(config, options[:profile], name) }] }
      end
    end

    include Readiness
    include Targets
    include ExtraTargets
    include Redeploy
    include Instance
    include Patch
    include Chores
  end
end
