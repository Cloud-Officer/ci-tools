# frozen_string_literal: true

module Deploy
  module Rollout
    WARMUP = 60 # Warmup period after scale-up

    # Instance types that use load balancer health checks
    LOAD_BALANCED_INSTANCES = %w[api grpc].freeze

    # ASG lifecycle states of instances on their way out
    TERMINATING_STATES = %w[Terminating Terminating:Wait Terminating:Proceed Terminated].freeze

    # CloudFormation stack statuses to query
    ACTIVE_STACK_STATUSES = %w[CREATE_IN_PROGRESS CREATE_FAILED CREATE_COMPLETE ROLLBACK_IN_PROGRESS ROLLBACK_FAILED ROLLBACK_COMPLETE UPDATE_IN_PROGRESS UPDATE_COMPLETE_CLEANUP_IN_PROGRESS UPDATE_COMPLETE UPDATE_FAILED UPDATE_ROLLBACK_IN_PROGRESS UPDATE_ROLLBACK_FAILED UPDATE_ROLLBACK_COMPLETE_CLEANUP_IN_PROGRESS UPDATE_ROLLBACK_COMPLETE REVIEW_IN_PROGRESS IMPORT_IN_PROGRESS IMPORT_COMPLETE IMPORT_ROLLBACK_IN_PROGRESS IMPORT_ROLLBACK_FAILED IMPORT_ROLLBACK_COMPLETE].freeze
    STACK_WAIT_TIMEOUT = 3600
    NO_STACK_UPDATES = 'No updates are to be performed'
    ASG_BASELINE_TAG = 'deploy-rb:rollout-baseline'
    ASG_SUSPENDED_TAG = 'deploy-rb:suspended-processes'
    ROLLOUT_SUSPENDED_PROCESSES = %w[AlarmNotification AZRebalance].freeze
    ASG_BASELINE_FORMAT = /\Adesired=(?<desired>\d+),max=(?<max>\d+)\z/
    EC2_FILTER_VALUE_LIMIT = 200

    DeployContext =
      Struct.new(:options, :asg, :ami_id, :stack) do
        def stack_name
          stack[:stack_name]
        end

        def parameters
          stack[:parameters]
        end

        def prefix
          stack[:prefix]
        end

        def ssm_prefix
          stack[:ssm_prefix]
        end
      end

    RollingDeploy = Struct.new(:asg_client, :asg, :mixed_params, :elb, :target_group_arn, :options, :ami_id)

    # Backstop only. The authoritative set of secret parameters is read from the
    # template's NoEcho flags by fetch_no_echo_parameter_keys. Adding a name here is
    # not how a new secret gets protected -- marking it NoEcho in the template is.
    CFN_KNOWN_SECRET_PARAMETERS = %w[DbPassword MqPassword SendGridApiKey].freeze
    CFN_MASKED_PARAMETER_VALUE = '****'

    public_constant :WARMUP, :LOAD_BALANCED_INSTANCES, :TERMINATING_STATES, :ACTIVE_STACK_STATUSES, :STACK_WAIT_TIMEOUT, :NO_STACK_UPDATES, :ASG_BASELINE_TAG, :ASG_SUSPENDED_TAG, :ROLLOUT_SUSPENDED_PROCESSES, :ASG_BASELINE_FORMAT, :EC2_FILTER_VALUE_LIMIT, :DeployContext, :RollingDeploy, :CFN_KNOWN_SECRET_PARAMETERS, :CFN_MASKED_PARAMETER_VALUE

    module Discovery
      private

      def load_balanced_instance?(instance)
        LOAD_BALANCED_INSTANCES.include?(instance)
      end

      def find_auto_scaling_group(asg_resources, stack_name, options)
        log('Checking auto scaling groups...')
        pattern = /\A#{Regexp.escape(stack_name)}-#{Regexp.escape(options[:instance])}-[^-]+\z/
        matches = asg_resources.groups.each_with_object({}) { |group, found| found[group.auto_scaling_group_name] = group if group.auto_scaling_group_name.match?(pattern) }
        name, group = single_match!(matches, 'auto scaling group')

        log("Auto scaling group #{name} found with desired capacity at #{group.desired_capacity}.")
        asg = { name: name, desired_capacity: group.desired_capacity, min_size: group.min_size, max_size: group.max_size }
        baseline = asg_baseline(group.data.tags, group.min_size)
        return asg if baseline.nil?

        log_warn("#{name} is still scaled up from an unfinished rollout: using its capacity from before it (desired #{baseline[:desired_capacity]}, max #{baseline[:max_size]}).")
        asg.merge(baseline)
      end

      def asg_baseline(tags, min_size)
        tag = Array(tags).find { |candidate| candidate.key == ASG_BASELINE_TAG }
        return if tag.nil?

        match = tag.value.to_s.match(ASG_BASELINE_FORMAT)
        desired = match && Integer(match[:desired], 10)
        max = match && Integer(match[:max], 10)
        raise(PreflightError, "Tag #{ASG_BASELINE_TAG} of #{tag.resource_id} is invalid: #{tag.value}") unless match && desired >= min_size && max >= desired

        { desired_capacity: desired, max_size: max }
      end

      def find_target_group(elb, stack_name, options)
        ports = options[:instance] == 'grpc' ? ['8443-HTTP2'] : %w[80 443]
        names = ports.map { |port| "#{stack_name.split('-').first}-#{port}" }
        log('Checking load balancer target groups...')

        matches =
          elb.describe_target_groups.each_with_object({}) do |page, found|
            page.target_groups.each { |group| found[group.target_group_name] = group.target_group_arn if names.include?(group.target_group_name) }
          end

        single_match!(matches, 'load balancer target group').last
      end

      def find_cloudformation_stack(cfn, options)
        log('Checking cloudformation stacks...')
        pattern = /\A#{environment_pattern(options[:environment])}-StackInstances-[^-]+\z/

        matches =
          cfn.list_stacks({ stack_status_filter: ACTIVE_STACK_STATUSES }).each_with_object({}) do |page, found|
            page.stack_summaries.each { |stack| found[stack.stack_name] = stack.stack_status if stack.stack_name.match?(pattern) }
          end

        name, status = single_match!(matches, 'cloudformation stack')
        log("Stack #{name} found with status #{status}.")
        name
      end

      def parameter_prefix_for(instance)
        case instance
        when 'api', 'grpc' then instance.upcase
        else instance.capitalize
        end
      end

      def discover_cfn_stack_context(cfn, options)
        stack_name = find_cloudformation_stack(cfn, options)
        stacks_response = cfn.describe_stacks({ stack_name: stack_name }).stacks
        raise("Unable to describe stack #{stack_name}") if stacks_response.empty?

        environment = stack_name.split('-').first.tr('0-9', '')
        subnet = extract_subnet_number(stack_name)
        {
          stack_name: stack_name,
          stack_status: stacks_response.first.stack_status,
          # Parameters is an optional member: the SDK returns nil for a stack that
          # declares none, and every consumer below iterates it.
          parameters: stacks_response.first.parameters || [],
          secret_parameter_keys: fetch_no_echo_parameter_keys(cfn, stack_name),
          environment: environment,
          subnet: subnet,
          prefix: parameter_prefix_for(options[:instance].to_s),
          ssm_prefix: "/#{environment}/#{subnet}"
        }
      end

      def discover_load_balancer(stack_name, options)
        return [nil, nil] unless load_balanced_instance?(options[:instance])

        elb = Aws::ElasticLoadBalancingV2::Client.new
        [elb, find_target_group(elb, stack_name, options)]
      end

      def build_deploys(targets, ami_ids, _options)
        ctx = targets[:ctx]
        targets[:instances].to_h { |name, target| [name, DeployContext.new(options: target[:options], asg: target[:asg], ami_id: ami_ids[name], stack: ctx.merge(prefix: parameter_prefix_for(name)))] }
      end

      def discover_deploy_targets(names, options)
        cfn = Aws::CloudFormation::Client.new
        ctx = discover_cfn_stack_context(cfn, instance_options(options, names.first))
        asg_resources = Aws::AutoScaling::Resource.new

        instances =
          map_instances(names) do |name|
            per_instance = instance_options(options, name)
            asg = find_auto_scaling_group(asg_resources, ctx[:stack_name], per_instance)
            elb, target_group_arn = discover_load_balancer(ctx[:stack_name], per_instance)
            { options: per_instance, asg: asg, elb: elb, target_group_arn: target_group_arn }
          end

        { cfn: cfn, ctx: ctx, asg_resources: asg_resources, instances: instances }
      end
    end

    module Stack
      private

      def resolve_parameter_value(key, deploy)
        case key
        when "#{deploy.prefix}ImageId" then deploy.ami_id
        when "#{deploy.prefix}MinSize" then deploy.asg[:min_size].to_s
        when "#{deploy.prefix}MaxSize" then deploy.asg[:max_size].to_s
        when "#{deploy.prefix}DesiredCapacity" then deploy.asg[:desired_capacity].to_s
        when "#{deploy.prefix}InstanceType" then deploy.options[:type]
        when 'SpotTargetCapacity' then deploy.options[:spot_target_capacity]&.to_s
        end
      end

      # describe_stacks reports every NoEcho parameter's value as "****". Sending that
      # masked string back in update_stack overwrites the real secret with literal
      # asterisks, so each one has to be resent with use_previous_value instead.
      def fetch_no_echo_parameter_keys(cfn, stack_name)
        cfn.get_template_summary({ stack_name: stack_name }).parameters.filter_map do |parameter|
          parameter.parameter_key if parameter.no_echo
        end
      end

      def mark_cfn_secrets_for_previous_value!(parameters, secret_keys)
        protected_keys = CFN_KNOWN_SECRET_PARAMETERS | secret_keys

        parameters.each do |parameter|
          next unless protected_keys.include?(parameter.parameter_key) || parameter.parameter_value == CFN_MASKED_PARAMETER_VALUE

          parameter.parameter_value = nil
          parameter.use_previous_value = true
        end
      end

      def latest_stack_event_id(cfn, stack_name)
        cfn.describe_stack_events({ stack_name: stack_name }).stack_events.first&.event_id
      end

      def new_stack_events(cfn, stack_name, last_event_id)
        events = []
        cfn.describe_stack_events({ stack_name: stack_name }).each_page do |page|
          page.stack_events.each do |event|
            return events.reverse if event.event_id == last_event_id

            events << event
          end
        end
        events.reverse
      end

      def log_stack_event(event)
        message = "Stack event: #{event.logical_resource_id} (#{event.resource_type}) #{event.resource_status}"
        message += ": #{event.resource_status_reason}" unless event.resource_status_reason.to_s.empty?
        log(message)
      end

      def wait_for_stack_update(cfn, stack_name, last_event_id = nil)
        failure_states = %w[UPDATE_FAILED UPDATE_ROLLBACK_COMPLETE UPDATE_ROLLBACK_FAILED ROLLBACK_COMPLETE ROLLBACK_FAILED]
        poll_until(description: "waiting for stack #{stack_name} to update") do
          events = with_network_retries("reading the events of #{stack_name}") { new_stack_events(cfn, stack_name, last_event_id) }
          events.each { |event| log_stack_event(event) }
          last_event_id = events.last.event_id unless events.empty?

          response = with_network_retries("describing #{stack_name}") { cfn.describe_stacks({ stack_name: stack_name }).stacks }
          raise("Unable to describe stack #{stack_name}") if response.empty?

          stack = response.first

          if failure_states.include?(stack.stack_status)
            message = "Stack #{stack_name} update failed with status #{stack.stack_status}"
            message += ": #{stack.stack_status_reason}" unless stack.stack_status_reason.to_s.empty?
            raise(message)
          end

          stack.stack_status == 'UPDATE_COMPLETE'
        end
      end

      def apply_stack_update(cfn, stack_name, parameters)
        last_event_id = with_network_retries("reading the events of #{stack_name}") { latest_stack_event_id(cfn, stack_name) }
        update = { stack_name: stack_name, use_previous_template: true, parameters: parameters, capabilities: %w[CAPABILITY_IAM CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND], disable_rollback: false, client_request_token: "deploy-rb-#{SecureRandom.uuid}" }
        begin
          with_network_retries("starting the update of #{stack_name}") { cfn.update_stack(update) }
        rescue Aws::CloudFormation::Errors::ValidationError => e
          raise unless e.message.include?(NO_STACK_UPDATES)

          return :no_updates
        end
        wait_for_stack_update(cfn, stack_name, last_event_id)
        :updated
      end

      def update_cloudformation_stack(cfn, deploys)
        stack_name = deploys.first.stack_name
        images = deploys.map { |deploy| "#{deploy.prefix}ImageId #{deploy.ami_id}" }
                        .join(', ')
        log("Updating cloudformation stack #{stack_name} with #{images}...")
        result = apply_stack_update(cfn, stack_name, deploys.first.parameters)

        if result == :no_updates
          log_warn("Nothing to update in stack #{stack_name}: #{NO_STACK_UPDATES}.")
        else
          log("Update completed successfully for cloudformation stack #{stack_name} with #{images}.")
        end

        result
      end
    end

    module Capacity
      private

      def fetch_asg_mixed_parameters(environment, subnet)
        ssm = Aws::SSM::Client.new
        names = ["/#{environment}/#{subnet}/OnDemandPercentAbove", "/#{environment}/#{subnet}/OnDemandBaseCapacity"]
        response = with_network_retries('reading the ASG mixed parameters') { ssm.get_parameters({ names: names, with_decryption: true }) }
        result = {}
        response.parameters.each do |param|
          case param[:name]
          when "/#{environment}/#{subnet}/OnDemandPercentAbove" then result[:percent_above] = param.value.to_s
          when "/#{environment}/#{subnet}/OnDemandBaseCapacity" then result[:base_capacity] = param.value.to_s
          end
        end

        raise('Unable to load ASG mixed parameters: OnDemandPercentAbove') if result[:percent_above].nil?
        raise('Unable to load ASG mixed parameters: OnDemandBaseCapacity') if result[:base_capacity].nil?

        result
      end

      def extract_subnet_number(stack_name)
        digits = stack_name.split('-').first.scan(/\d+/).first
        raise("Unable to extract subnet number from stack name '#{stack_name}'") if digits.nil?

        Integer(digits, 10)
      end

      def update_asg_capacity(asg_client, asg_name, base_capacity:, percent_above:, desired_capacity: nil, max_size: nil)
        params = {
          auto_scaling_group_name: asg_name,
          mixed_instances_policy: {
            instances_distribution: {
              on_demand_base_capacity: base_capacity,
              on_demand_percentage_above_base_capacity: percent_above
            }
          }
        }
        params[:desired_capacity] = desired_capacity unless desired_capacity.nil?
        params[:max_size] = max_size unless max_size.nil?
        with_network_retries("updating ASG #{asg_name}") { asg_client.update_auto_scaling_group(params) }
      end

      def resolve_capacity_factors(options)
        asg_increase = options[:environment].start_with?('prod') ? 3 : 1
        asg_multiplier = 2

        if options[:preserve_desired_capacity]
          asg_increase = 0
          asg_multiplier = 1
        end

        { asg_increase: asg_increase, asg_multiplier: asg_multiplier }
      end

      def compute_asg_capacity_plan(asg, asg_increase:, asg_multiplier:)
        new_capacity = (asg[:desired_capacity] * asg_multiplier) + asg_increase
        new_max = asg[:max_size] < new_capacity ? (asg[:max_size] * asg_multiplier) + asg_increase : nil
        { new_capacity: new_capacity, new_max: new_max }
      end

      def asg_baseline_tag(name)
        { resource_id: name, resource_type: 'auto-scaling-group', key: ASG_BASELINE_TAG }
      end

      def record_asg_baseline(asg_client, asg)
        tag = asg_baseline_tag(asg[:name]).merge(value: "desired=#{asg[:desired_capacity]},max=#{asg[:max_size]}", propagate_at_launch: false)
        with_network_retries("recording the capacity of #{asg[:name]}") { asg_client.create_or_update_tags({ tags: [tag] }) }
      end

      def clear_asg_baseline(asg_client, name)
        with_network_retries("clearing the rollout tag of #{name}") { asg_client.delete_tags({ tags: [asg_baseline_tag(name)] }) }
      end

      def suspended_by_deploy(group)
        tag = Array(group.tags).find { |candidate| candidate.key == ASG_SUSPENDED_TAG }
        tag.nil? ? [] : tag.value.split & ROLLOUT_SUSPENDED_PROCESSES
      end

      def suspend_scaling(asg_client, name)
        group = describe_asg(asg_client, name)
        processes = ROLLOUT_SUSPENDED_PROCESSES - Array(group.suspended_processes).map(&:process_name)
        owned = suspended_by_deploy(group) | processes
        return if processes.empty?

        log("Suspending #{processes.join(', ')} on #{name}...")
        tag = { resource_id: name, resource_type: 'auto-scaling-group', key: ASG_SUSPENDED_TAG, value: owned.join(' '), propagate_at_launch: false }
        with_network_retries("recording the suspended processes of #{name}") { asg_client.create_or_update_tags({ tags: [tag] }) }
        with_network_retries("suspending the scaling of #{name}") { asg_client.suspend_processes({ auto_scaling_group_name: name, scaling_processes: processes }) }
      end

      def resume_scaling(asg_client, name)
        group = describe_asg(asg_client, name)
        return if Array(group.tags).none? { |tag| tag.key == ASG_SUSPENDED_TAG }

        processes = suspended_by_deploy(group)
        unless processes.empty?
          log("Resuming #{processes.join(', ')} on #{name}...")
          with_network_retries("resuming the scaling of #{name}") { asg_client.resume_processes({ auto_scaling_group_name: name, scaling_processes: processes }) }
        end
        with_network_retries("clearing the suspension tag of #{name}") { asg_client.delete_tags({ tags: [asg_baseline_tag(name).merge(key: ASG_SUSPENDED_TAG)] }) }
      end

      def print_resume_commands(name)
        log_warn("Autoscaling may still be suspended on #{name}. A rerun resumes it; by hand, resume only the processes listed in its #{ASG_SUSPENDED_TAG} tag, once its healthy instances are safe from scale-in:")
        log_warn("  #{Shellwords.join(['aws', 'autoscaling', 'resume-processes', *aws_profile_arguments, '--auto-scaling-group-name', name, '--scaling-processes', *ROLLOUT_SUSPENDED_PROCESSES])}")
        log_warn("  #{Shellwords.join(['aws', 'autoscaling', 'delete-tags', *aws_profile_arguments, '--tags', "ResourceId=#{name},ResourceType=auto-scaling-group,Key=#{ASG_SUSPENDED_TAG}"])}")
      end
    end

    module Groups
      private

      def wait_for_healthy_instances(elb, target_group_arn)
        log('Waiting for all instances to be healthy...')
        poll_until(description: 'waiting for healthy instances') do
          descriptions = with_network_retries('reading target health') { elb.describe_target_health({ target_group_arn: target_group_arn }).target_health_descriptions }

          if descriptions.empty?
            log('No targets registered yet...')
            next false
          end

          unhealthy = descriptions.count { |h| h.target_health.state != 'healthy' }
          log("Waiting on #{unhealthy} unhealthy targets...")
          unhealthy.zero?
        end
      end

      def wait_for_asg_instance_count(asg_client, asg_name, target_count, direction:)
        raise(ArgumentError, "Invalid direction #{direction.inspect}, expected :up or :down") unless %i[up down].include?(direction)

        poll_until(description: "waiting for ASG #{asg_name} to reach #{target_count} instances") do
          response = with_network_retries("describing ASG #{asg_name}") { asg_client.describe_auto_scaling_groups({ auto_scaling_group_names: [asg_name] }).auto_scaling_groups }
          raise("Unable to describe ASG #{asg_name}") if response.empty?

          instances = response.first.instances
          count = direction == :up ? instances.count { |i| i.lifecycle_state == 'InService' } : instances.count { |i| !TERMINATING_STATES.include?(i.lifecycle_state) }
          log("Waiting on instances #{count}/#{target_count}...")
          direction == :up ? count >= target_count : count <= target_count
        end
      end

      def healthy_target_ids(elb, target_group_arn)
        descriptions = with_network_retries('reading target health') { elb.describe_target_health({ target_group_arn: target_group_arn }).target_health_descriptions }
        descriptions.filter_map { |description| description.target.id if description.target_health.state == 'healthy' }
      end

      def describe_asg(asg_client, name)
        groups = with_network_retries("describing ASG #{name}") { asg_client.describe_auto_scaling_groups({ auto_scaling_group_names: [name] }).auto_scaling_groups }
        raise("Unable to describe ASG #{name}") if groups.empty?

        groups.first
      end

      def active_instance_ids(group)
        group.instances.filter_map { |instance| instance.instance_id unless TERMINATING_STATES.include?(instance.lifecycle_state) }
      end

      def instance_images(group)
        client = Aws::EC2::Client.new
        instances =
          active_instance_ids(group).each_slice(EC2_FILTER_VALUE_LIMIT).flat_map do |ids|
            with_network_retries("reading the AMIs of #{group.auto_scaling_group_name}") { client.describe_instances({ filters: [{ name: 'instance-id', values: ids }] }).flat_map(&:reservations).flat_map(&:instances) }
          end
        instances.to_h { |instance| [instance.instance_id, instance.image_id] }
      end

      def stale_instance_ids(group, ami_id)
        instance_images(group).reject { |_id, image| image == ami_id }
                              .keys
      end

      def in_service_ids(group)
        group.instances.filter_map { |instance| instance.instance_id if instance.lifecycle_state == 'InService' }
      end

      def instance_ids_on(group, ami_id)
        instance_images(group).select { |_id, image| image == ami_id }
                              .keys
      end

      def check_stale_instances(asg_client, deploy, scaled_up:)
        name = deploy.asg[:name]
        group = describe_asg(asg_client, name)
        stale = stale_instance_ids(group, deploy.ami_id)
        return if stale.empty?

        message = "#{name} still has #{stale.size} instance(s) on a previous AMI after the scale-down: #{stale.join(', ')}."
        raise("No instance of #{name} runs #{deploy.ami_id}: #{message}") if scaled_up && (active_instance_ids(group) - stale).empty?

        log_warn("WARNING: #{message}")
      end
    end

    module Rolling
      private

      def warm_up_after_scale_up(rollout)
        wait_for_healthy_instances(rollout.elb, rollout.target_group_arn) if load_balanced_instance?(rollout.options[:instance])
        wait_for_new_instances(rollout)

        log('Waiting for cache/instances to warm up...')
        sleep(WARMUP)
        check_new_instances(rollout)
        wait_for_new_instances(rollout)
      end

      def ready_instance_ids(rollout, group)
        ready = in_service_ids(group)
        load_balanced_instance?(rollout.options[:instance]) ? ready & healthy_target_ids(rollout.elb, rollout.target_group_arn) : ready
      end

      def wait_for_new_instances(rollout)
        name = rollout.asg[:name]
        wanted = [rollout.asg[:desired_capacity], 1].max

        poll_until(description: "waiting for #{wanted} healthy instance(s) of #{name} on #{rollout.ami_id}") do
          group = describe_asg(rollout.asg_client, name)
          ready = instance_ids_on(group, rollout.ami_id) & ready_instance_ids(rollout, group)
          log("Waiting on new instances #{ready.size}/#{wanted}...")
          ready.size >= wanted
        end
      end

      def scale_down_after_deploy(rollout, new_capacity)
        asg = rollout.asg
        mixed_params = rollout.mixed_params

        if rollout.options[:skip_scale_down]
          log("Setting max_size to #{asg[:max_size]}...")
          update_asg_capacity(rollout.asg_client, asg[:name], base_capacity: mixed_params[:base_capacity], percent_above: mixed_params[:percent_above], max_size: asg[:max_size])
          return
        end

        log("Setting desired capacity from #{new_capacity} to #{asg[:desired_capacity]}...")
        update_asg_capacity(rollout.asg_client, asg[:name], base_capacity: mixed_params[:base_capacity], percent_above: mixed_params[:percent_above], desired_capacity: asg[:desired_capacity], max_size: asg[:max_size])

        if load_balanced_instance?(rollout.options[:instance])
          sleep(POLL_INTERVAL)
          wait_for_healthy_instances(rollout.elb, rollout.target_group_arn)
        end

        log('Waiting for auto scaling group to stop the instances...')
        wait_for_asg_instance_count(rollout.asg_client, asg[:name], asg[:desired_capacity], direction: :down)
      end

      def print_scale_down_commands(rollout)
        asg = rollout.asg
        name = asg[:name]
        params = rollout.mixed_params
        policy = { InstancesDistribution: { OnDemandBaseCapacity: Integer(params[:base_capacity].to_s, 10), OnDemandPercentageAboveBaseCapacity: Integer(params[:percent_above].to_s, 10) } }
        log_warn("WARNING: #{name} stays scaled up and costs more until someone acts: its new instances were not seen healthy, so scaling down could end the healthy old ones and keep them.")
        log_warn('Rerun the deploy, or once the new instances are healthy (or to give up), scale it down by hand:')
        log_warn("  #{Shellwords.join(['aws', 'autoscaling', 'update-auto-scaling-group', *aws_profile_arguments, '--auto-scaling-group-name', name, '--desired-capacity', asg[:desired_capacity].to_s, '--max-size', asg[:max_size].to_s, '--mixed-instances-policy', JSON.generate(policy)])}")
        log_warn("  #{Shellwords.join(['aws', 'autoscaling', 'delete-tags', *aws_profile_arguments, '--tags', "ResourceId=#{name},ResourceType=auto-scaling-group,Key=#{ASG_BASELINE_TAG}"])}")
        print_resume_commands(name)
      end

      def scale_up_for_rollout(rollout, plan)
        asg = rollout.asg
        new_capacity = plan[:new_capacity]
        scaling_up = new_capacity > asg[:desired_capacity]
        if scaling_up
          record_asg_baseline(rollout.asg_client, asg)
          suspend_scaling(rollout.asg_client, asg[:name])
        end

        log("Increasing desired capacity from #{asg[:desired_capacity]} to #{new_capacity}...")
        update_asg_capacity(rollout.asg_client, asg[:name], base_capacity: rollout.mixed_params[:base_capacity], percent_above: 100, desired_capacity: new_capacity, max_size: plan[:new_max])
        return unless scaling_up

        log('Waiting for auto scaling group to start the instances...')
        wait_for_asg_instance_count(rollout.asg_client, asg[:name], new_capacity, direction: :up)
        warm_up_after_scale_up(rollout)
      rescue StandardError, SignalException => e
        print_scale_down_commands(rollout) if rollout.options[:'skip-rollback'] || e.is_a?(SignalException)
        raise
      end

      def run_rolling_deploy(rollout, new_capacity)
        scale_down_after_deploy(rollout, new_capacity)
      ensure
        log('Restoring ASG mixed-instances policy...')
        update_asg_capacity(rollout.asg_client, rollout.asg[:name], base_capacity: rollout.mixed_params[:base_capacity], percent_above: rollout.mixed_params[:percent_above])
      end

      def run_rolling_deploy_with_capacity_rollback(rollout, plan)
        run_rolling_deploy(rollout, plan[:new_capacity])
      rescue StandardError, SignalException => e
        raise unless rollout.options[:'skip-rollback'] || e.is_a?(SignalException)

        asg = rollout.asg
        log_warn("Rolling deploy failed, restoring desired capacity to #{asg[:desired_capacity]}...")
        begin
          update_asg_capacity(rollout.asg_client, asg[:name], base_capacity: rollout.mixed_params[:base_capacity], percent_above: rollout.mixed_params[:percent_above], desired_capacity: asg[:desired_capacity], max_size: asg[:max_size])
          clear_asg_baseline(rollout.asg_client, asg[:name])
          resume_scaling(rollout.asg_client, asg[:name])
        rescue StandardError => e
          log_warn("WARNING: failed to restore auto scaling group capacity - #{asg[:name]} may still be scaled up")
          log_warn(e.full_message)
        end

        raise
      end
    end

    module Deploys
      private

      def deploy_to_targets(targets, ami_ids, options, healthchecks = nil)
        ctx = targets[:ctx]
        targets = targets.merge(instances: targets[:instances].slice(*ami_ids.keys))
        deploys = build_deploys(targets, ami_ids, options)
        mixed_params = fetch_asg_mixed_parameters(ctx[:environment], ctx[:subnet])

        ssm_snapshot = deploys.values.map { |deploy| capture_ssm_snapshot(deploy) }
                              .reduce({}, :merge)
        update_ssm_parameters_with_rollback(deploys.values, ssm_snapshot)
        mark_cfn_secrets_for_previous_value!(ctx[:parameters], ctx[:secret_parameter_keys])
        notify(:stack_updated) if update_stack_or_escalate(targets[:cfn], deploys.values, ssm_snapshot) == :updated

        with_rollout_rollback(targets, deploys, ssm_snapshot, mixed_params, options) do
          roll_out_deploys(targets, deploys, mixed_params, options)
          run_healthchecks(healthchecks, strict: !options[:'skip-rollback'])
        end

        log('Deployment completed successfully.')
      end

      def update_stack_or_escalate(cfn, deploys, ssm_snapshot)
        update_stack_with_ssm_rollback(cfn, deploys, ssm_snapshot)
      rescue StandardError => e
        raise unless transient_error?(e)

        raise(DeployErrors::NeedsHuman, "The update of #{deploys.first.stack_name} may still be running in AWS: #{e.message}")
      end

      def roll_out_deploys(targets, deploys, mixed_params, options)
        factors = resolve_capacity_factors(options)
        asg_client = targets[:asg_resources].client

        deploy_each(deploys.keys, parallel: !options[:sequential_rollout], label: 'Deployment') do |name|
          roll_out_instance(asg_client, deploys[name], targets[:instances][name], mixed_params, factors)
        end
      end

      def with_rollout_rollback(targets, deploys, ssm_snapshot, mixed_params, options)
        yield
      rescue StandardError => e
        raise(DeployErrors::NeedsHuman, "#{e.message} (--skip-rollback: nothing was rolled back)") if options[:'skip-rollback']

        roll_back_after(e, targets, deploys, ssm_snapshot, mixed_params)
      end

      def rollout_capacity_plan(asg, group, stale, factors)
        plan = compute_asg_capacity_plan(asg, **factors)
        return plan if factors[:asg_multiplier] == 1

        capacity = [plan[:new_capacity], stale.size + asg[:desired_capacity] + factors[:asg_increase], group.desired_capacity].max
        { new_capacity: capacity, new_max: asg[:max_size] < capacity ? [plan[:new_max], capacity].compact.max : nil }
      end

      def plan_instance_rollout(asg_client, deploy, factors)
        asg = deploy.asg
        name = asg[:name]
        group = describe_asg(asg_client, name)
        stale = stale_instance_ids(group, deploy.ami_id)
        unfinished = !asg_baseline(group.tags, group.min_size).nil?

        if stale.empty?
          log("Every instance of #{name} runs #{deploy.ami_id}.")
          return unfinished ? { new_capacity: asg[:desired_capacity], new_max: nil } : nil
        end

        log("#{name} still has #{stale.size} instance(s) on a previous AMI: #{stale.join(', ')}.")
        rollout_capacity_plan(asg, group, stale, factors)
      end

      def roll_out_instance(asg_client, deploy, target, mixed_params, factors)
        asg = deploy.asg
        plan = plan_instance_rollout(asg_client, deploy, factors)
        return resume_scaling(asg_client, asg[:name]) if plan.nil?

        rollout = RollingDeploy.new(asg_client: asg_client, asg: asg, mixed_params: mixed_params, elb: target[:elb], target_group_arn: target[:target_group_arn], options: deploy.options, ami_id: deploy.ami_id)
        groups = [{ name: asg[:name], from: asg[:desired_capacity], to: plan[:new_capacity] }]
        notify(:rollout_started, groups: groups)
        scale_up_for_rollout(rollout, plan)
        run_rolling_deploy_with_capacity_rollback(rollout, plan)
        check_stale_instances(asg_client, deploy, scaled_up: plan[:new_capacity] > asg[:desired_capacity]) unless deploy.options[:skip_scale_down]
        clear_asg_baseline(asg_client, asg[:name])
        resume_scaling(asg_client, asg[:name])
        notify(:rollout_done, groups: groups)

        log("Update completed successfully for Auto scaling group #{asg[:name]}.")
      end
    end

    module Rollback
      private

      def roll_back_after(error, targets, deploys, ssm_snapshot, mixed_params)
        log_warn("Deploy failed: #{error.message}")
        notify(:rollback_started, error: error.message)

        begin
          roll_back_deploy(targets, deploys, ssm_snapshot, mixed_params)
        rescue StandardError => e
          notify(:rollback_failed, error: error.message, rollback_error: e.message)
          deploys.each_value { |deploy| print_resume_commands(deploy.asg[:name]) }
          raise(DeployErrors::NeedsHuman, "Deploy failed (#{error.message}) and so did its rollback (#{e.message}): check the stack and its auto scaling groups.")
        end

        notify(:rollback_done, error: error.message)
        raise(DeployErrors::RolledBack, "Deploy failed and was rolled back to the previous AMIs: #{error.message}")
      end

      def roll_back_deploy(targets, deploys, ssm_snapshot, mixed_params)
        stack_name = deploys.values.first.stack_name
        log_warn("Rolling #{stack_name} back to the previous AMIs...")
        restore_ssm_parameters!(ssm_snapshot)
        apply_stack_update(targets[:cfn], stack_name, targets[:ctx][:parameters])
        asg_client = targets[:asg_resources].client

        deploy_each(deploys.keys, parallel: true, label: 'Rollback') do |name|
          roll_back_instance(asg_client, deploys[name], targets[:instances][name], mixed_params)
        end
      end

      def roll_back_instance(asg_client, deploy, target, mixed_params)
        asg = deploy.asg
        name = asg[:name]
        rollout = RollingDeploy.new(asg_client: asg_client, asg: asg, mixed_params: mixed_params, elb: target[:elb], target_group_arn: target[:target_group_arn], options: deploy.options, ami_id: deploy.ami_id)
        suspend_scaling(asg_client, name)
        group = describe_asg(asg_client, name)
        failed = instance_ids_on(group, deploy.ami_id)
        replace_failed_instances(rollout, group, failed) unless failed.empty?
        wait_for_remaining_instances(rollout, failed)

        log("Setting #{name} back to #{asg[:desired_capacity]} instance(s)...")
        update_asg_capacity(asg_client, name, base_capacity: mixed_params[:base_capacity], percent_above: mixed_params[:percent_above], desired_capacity: asg[:desired_capacity], max_size: asg[:max_size])
        wait_for_asg_instance_count(asg_client, name, asg[:desired_capacity], direction: :down)
        wait_for_healthy_instances(target[:elb], target[:target_group_arn]) if load_balanced_instance?(deploy.options[:instance])
        clear_asg_baseline(asg_client, name)
        resume_scaling(asg_client, name)
        log("Rolled back auto scaling group #{name}.")
      end

      def replace_failed_instances(rollout, group, failed)
        name = rollout.asg[:name]
        wanted = [rollout.asg[:desired_capacity], group.desired_capacity].min
        shortage = [wanted - (ready_instance_ids(rollout, group) - failed).size, 0].max
        capacity = group.desired_capacity + shortage
        log_warn("Replacing the #{failed.size} instance(s) of #{name} on #{rollout.ami_id}: #{failed.join(', ')}...")
        update_asg_capacity(rollout.asg_client, name, base_capacity: rollout.mixed_params[:base_capacity], percent_above: 100, desired_capacity: capacity, max_size: [group.max_size, capacity].max) if shortage.positive?
        wait_for_replacements(rollout, failed, wanted)
        failed.each { |instance_id| terminate_failed_instance(rollout.asg_client, instance_id) }
      end

      def wait_for_remaining_instances(rollout, failed)
        name = rollout.asg[:name]

        poll_until(description: "waiting for the remaining instances of #{name} to be healthy") do
          group = describe_asg(rollout.asg_client, name)
          active = active_instance_ids(group) - failed
          next true if active.size <= rollout.asg[:desired_capacity]

          unready = active - ready_instance_ids(rollout, group)
          log("Waiting on #{unready.size} unhealthy remaining instance(s)...")
          unready.empty?
        end
      end

      def wait_for_replacements(rollout, failed, wanted)
        name = rollout.asg[:name]

        poll_until(description: "waiting for #{wanted} healthy instance(s) of #{name} on the previous AMI") do
          group = describe_asg(rollout.asg_client, name)
          ready = ready_instance_ids(rollout, group) - failed
          log("Waiting on replacement instances #{ready.size}/#{wanted}...")
          ready.size >= wanted
        end
      end

      def terminate_failed_instance(asg_client, instance_id)
        log("Terminating #{instance_id}...")
        with_network_retries("terminating #{instance_id}") { asg_client.terminate_instance_in_auto_scaling_group({ instance_id: instance_id, should_decrement_desired_capacity: true }) }
      rescue Aws::AutoScaling::Errors::ValidationError => e
        log_warn("Could not terminate #{instance_id}: #{e.message}")
      end
    end

    include Discovery
    include Stack
    include Capacity
    include Groups
    include Rolling
    include Deploys
    include Rollback
  end
end
