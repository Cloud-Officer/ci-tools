# frozen_string_literal: true

# The IAM actions a deploy run needs, checked with the policy simulator.
module DeployPermissions
  LAMBDA = %w[lambda:PublishVersion cloudfront:ListDistributions cloudfront:GetDistributionConfig cloudfront:UpdateDistribution].freeze
  AMI = %w[ec2:DescribeInstances ec2:DescribeTags ec2:CreateImage ec2:DescribeImages ec2:DescribeSnapshots ssm:SendCommand ssm:GetCommandInvocation].freeze
  OTHER_DEPLOYS = %w[codedeploy:ListDeployments codedeploy:ListDeploymentInstances].freeze
  STACK = %w[cloudformation:ListStacks cloudformation:DescribeStacks cloudformation:GetTemplateSummary cloudformation:DescribeStackEvents cloudformation:UpdateStack ssm:GetParameters ssm:PutParameter].freeze
  ROLLOUT = %w[autoscaling:CreateOrUpdateTags autoscaling:DeleteTags autoscaling:DescribeAutoScalingGroups autoscaling:ResumeProcesses autoscaling:SuspendProcesses autoscaling:UpdateAutoScalingGroup ec2:DescribeInstances].freeze
  LOAD_BALANCER = %w[elasticloadbalancing:DescribeTargetGroups elasticloadbalancing:DescribeTargetHealth].freeze
  REDEPLOY = %w[cloudformation:ListStacks codedeploy:BatchGetDeployments codedeploy:CreateDeployment codedeploy:GetApplicationRevision codedeploy:GetDeployment codedeploy:GetDeploymentConfig codedeploy:GetDeploymentGroup codedeploy:ListDeployments codedeploy:RegisterApplicationRevision].freeze
  RESIZE = %w[ec2:DescribeInstanceTypes ec2:ModifyInstanceAttribute ec2:StartInstances ec2:StopInstances ssm:DescribeInstanceInformation].freeze
  PATCH = %w[ec2:DescribeInstances ec2:RebootInstances ssm:DescribeInstanceInformation ssm:GetCommandInvocation ssm:SendCommand].freeze
  LOCK = %w[ssm:PutParameter ssm:GetParameter ssm:DeleteParameter].freeze
  ROLLBACK = %w[autoscaling:TerminateInstanceInAutoScalingGroup].freeze
  INSTANCE_HEALTH = %w[ssm:SendCommand ssm:GetCommandInvocation].freeze
  PACKAGES = %w[ec2:DescribeInstances ec2:RebootInstances ssm:DescribeInstanceInformation ssm:GetCommandInvocation ssm:SendCommand].freeze
  ROOT_VOLUME = %w[ec2:CreateReplaceRootVolumeTask ec2:CreateTags ec2:DeleteVolume ec2:DescribeImages ec2:DescribeInstances ec2:DescribeReplaceRootVolumeTasks ec2:DescribeTags ssm:DescribeInstanceInformation ssm:GetCommandInvocation ssm:SendCommand].freeze

  USER_ARN = %r{\Aarn:[^:]+:iam::\d+:user/}
  ASSUMED_ROLE_ARN = %r{\Aarn:(?<partition>[^:]+):sts::(?<account>\d+):assumed-role/(?<role>[^/]+)/}
  SIMULATION_BATCH_SIZE = 50
  private_constant :LAMBDA, :AMI, :OTHER_DEPLOYS, :STACK, :ROLLOUT, :LOAD_BALANCER, :REDEPLOY, :RESIZE, :PATCH, :LOCK, :ROLLBACK, :INSTANCE_HEALTH, :PACKAGES, :ROOT_VOLUME, :USER_ARN, :ASSUMED_ROLE_ARN, :SIMULATION_BATCH_SIZE

  module_function

  def required(options, load_balanced:, building:, instance_checks: false)
    return { 'publishing the lambda': LAMBDA } if options[:lambda_publish_version]

    needs = {}
    needs[:'holding the deploy lock'] = LOCK unless options[:'skip-lock']
    return needs.merge(package_needs(options)) if options[:'update-packages']
    return needs.merge(root_volume_needs(options)) if options[:'replace-root-volume']

    needs[:'recreating the standalone instances'] = STACK if options[:'reset-instances']
    return needs if options[:'reset-instances'] && options[:instance].nil?

    needs.merge!(build_needs(options)) if building
    needs[:'looking for other deploys'] = OTHER_DEPLOYS unless options[:'skip-other-deploy-check']
    return needs if options[:create_ami_only] && building

    needs[:'updating the stack'] = STACK
    needs[:'rolling out the auto scaling groups'] = ROLLOUT
    needs[:'rolling back a failed rollout'] = ROLLBACK unless options[:'skip-rollback']
    needs[:'checking the new instances'] = INSTANCE_HEALTH if instance_checks
    needs[:'checking the load balancers'] = LOAD_BALANCER if load_balanced
    needs
  end

  def root_volume_needs(options)
    needs = { 'replacing the root volume': ROOT_VOLUME, 'redeploying the standalone instances': REDEPLOY }
    needs[:'looking for other deploys'] = OTHER_DEPLOYS unless options[:'skip-other-deploy-check']
    needs
  end

  def package_needs(options)
    needs = { 'updating the packages': PACKAGES, 'redeploying the standalone instances': REDEPLOY }
    needs[:'looking for other deploys'] = OTHER_DEPLOYS unless options[:'skip-other-deploy-check']
    needs
  end

  def build_needs(options)
    needs = { 'building the AMIs': AMI }
    needs[:'redeploying the standalone instances'] = REDEPLOY if options[:'redeploy-latest']
    needs[:'resizing the standalone instances'] = RESIZE if options[:resize]
    needs[:'patching the standalone instances'] = PATCH if options[:'patch-standalone']
    needs
  end

  def simulation_arn(iam, caller_arn)
    return caller_arn if caller_arn.match?(USER_ARN)

    role = caller_arn.match(ASSUMED_ROLE_ARN)
    return if role.nil?

    begin
      iam.get_role({ role_name: role[:role] }).role.arn
    rescue Aws::IAM::Errors::ServiceError
      "arn:#{role[:partition]}:iam::#{role[:account]}:role/#{role[:role]}"
    end
  end

  def denied(iam, arn, actions)
    actions.each_slice(SIMULATION_BATCH_SIZE).flat_map do |slice|
      results = iam.simulate_principal_policy({ policy_source_arn: arn, action_names: slice }).flat_map(&:evaluation_results)
      results.filter_map { |result| result.eval_action_name unless result.eval_decision == 'allowed' }
    end
  end
end
