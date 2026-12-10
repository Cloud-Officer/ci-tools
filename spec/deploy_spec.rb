# frozen_string_literal: true

CLOUDFRONT_DISTRIBUTION_DEFAULTS = {
  custom_error_responses: { quantity: 0 },
  price_class: 'PriceClass_All',
  web_acl_id: '',
  http_version: 'http2',
  is_ipv6_enabled: true,
  staging: false
}.freeze

# The CloudFront default_cache_behavior shape, written once. All three call sites
# need the same five required members; only lambda_function_associations varies.
def default_cache_behavior(overrides = {})
  {
    target_origin_id: 'origin1',
    viewer_protocol_policy: 'redirect-to-https',
    allowed_methods: { quantity: 2, items: %w[GET HEAD] },
    forwarded_values: { query_string: false, cookies: { forward: 'none' } },
    min_ttl: 0
  }.merge(overrides)
end

def build_distribution_item(overrides = {})
  {
    id: 'DIST123',
    arn: 'arn:aws:cloudfront::123:distribution/DIST123',
    status: 'Deployed',
    last_modified_time: Time.now,
    domain_name: 'd123.cloudfront.net',
    comment: '',
    aliases: { quantity: 1, items: ['beta.example.com'] },
    origins: { quantity: 1, items: [{ id: 'origin1', domain_name: 'origin.example.com' }] },
    default_cache_behavior: default_cache_behavior,
    cache_behaviors: { quantity: 0 },
    restrictions: { geo_restriction: { restriction_type: 'none', quantity: 0 } },
    viewer_certificate: {},
    enabled: true
  }.merge(CLOUDFRONT_DISTRIBUTION_DEFAULTS).merge(overrides)
end

module Deploy; end

RSpec.describe(Deploy) do
  def build_instance_response(id, name, state_code: 16, state_name: 'running')
    { reservations: [{ instances: [{ instance_id: id, state: { code: state_code, name: state_name }, tags: [{ key: 'Name', value: name }] }] }] }
  end

  def build_instances_response(names)
    { reservations: [{ instances: names.each_with_index.map { |name, i| { instance_id: "i-#{i}", state: { code: 16, name: 'running' }, tags: [{ key: 'Name', value: name }] } } }] }
  end

  def build_asg_list(names)
    { auto_scaling_groups: names.flat_map { |name| build_asg_data(name)[:auto_scaling_groups] } }
  end

  def build_stack_list(names)
    { stack_summaries: names.map { |name| { stack_name: name, stack_status: 'UPDATE_COMPLETE', creation_time: Time.now } } }
  end

  def build_target_group_list(names)
    { target_groups: names.map { |name| { target_group_name: name, target_group_arn: "arn:aws:tg/#{name}" } } }
  end

  def build_deploy_context(parameters: [], ami_id: 'ami-123', asg: { min_size: 1, max_size: 4, desired_capacity: 2 }, options: { type: 't3.micro' })
    DeployContext.new(options: options, asg: asg, ami_id: ami_id, stack: { stack_name: 'test-stack', parameters: parameters, prefix: 'API', ssm_prefix: '/beta/1' })
  end

  def instance_map(**pairs)
    pairs.transform_keys(&:to_s)
  end

  def build_rollout(asg_client, asg, mixed_params, options, elb: nil, target_group_arn: nil)
    RollingDeploy.new(asg_client: asg_client, asg: asg, mixed_params: mixed_params, elb: elb, target_group_arn: target_group_arn, options: options)
  end

  def build_asg_data(name, min: 1, max: 4, desired: 2, instances: [])
    { auto_scaling_groups: [{ auto_scaling_group_name: name, min_size: min, max_size: max, desired_capacity: desired, default_cooldown: 300, availability_zones: ['us-east-1a'], health_check_type: 'EC2', created_time: Time.now, instances: instances }] }
  end

  def build_asg_instance(id, lifecycle_state: 'InService')
    { instance_id: id, lifecycle_state: lifecycle_state, availability_zone: 'us-east-1a', health_status: 'Healthy', protected_from_scale_in: false }
  end

  def build_distribution_list(items, is_truncated: false, next_marker: nil)
    list = { marker: '', max_items: 100, is_truncated: is_truncated, quantity: items.length, items: items }
    list[:next_marker] = next_marker unless next_marker.nil?
    { distribution_list: list }
  end

  def build_cf_config(lambda_assoc = { quantity: 0, items: [] })
    {
      etag: 'E123',
      distribution_config: {
        caller_reference: 'ref',
        origins: { quantity: 1, items: [{ id: 'origin1', domain_name: 'origin.example.com' }] },
        default_cache_behavior: default_cache_behavior(lambda_function_associations: lambda_assoc),
        comment: '',
        enabled: true
      }
    }
  end

  def build_distribution_double(dist_id, _arn, quantity, items)
    associations = instance_double(Aws::CloudFront::Types::LambdaFunctionAssociations, quantity: quantity, items: items)
    cache_behavior = instance_double(Aws::CloudFront::Types::DefaultCacheBehavior, lambda_function_associations: associations)
    instance_double(Aws::CloudFront::Types::DistributionSummary, id: dist_id, default_cache_behavior: cache_behavior)
  end

  def build_lambda_item(arn, event_type = 'viewer-request')
    instance_double(Aws::CloudFront::Types::LambdaFunctionAssociation, lambda_function_arn: arn, event_type: event_type)
  end

  describe 'constants' do
    it 'defines POLL_INTERVAL as 15' do
      expect(POLL_INTERVAL).to(eq(15))
    end

    it 'defines WARMUP as 60' do
      expect(WARMUP).to(eq(60))
    end

    it 'defines LOAD_BALANCED_INSTANCES as frozen array', :aggregate_failures do
      expect(LOAD_BALANCED_INSTANCES).to(eq(%w[api grpc]))
      expect(LOAD_BALANCED_INSTANCES).to(be_frozen)
    end

    it 'defines ACTIVE_STACK_STATUSES as frozen array', :aggregate_failures do
      expect(ACTIVE_STACK_STATUSES).to(include('CREATE_COMPLETE', 'UPDATE_COMPLETE'))
      expect(ACTIVE_STACK_STATUSES).to(be_frozen)
    end
  end

  describe '#log' do
    it 'prefixes stdout messages with a fixed-width 24h local timestamp' do
      allow(Time).to(receive(:now).and_return(Time.new(2026, 1, 2, 3, 4, 5)))
      expect { log('hello') }
        .to(output("2026-01-02 03:04:05 hello\n").to_stdout)
    end
  end

  describe '#log_warn' do
    it 'prefixes stderr messages with a fixed-width 24h local timestamp' do
      allow(Time).to(receive(:now).and_return(Time.new(2026, 1, 2, 23, 4, 5)))
      expect { log_warn('oops') }
        .to(output("2026-01-02 23:04:05 oops\n").to_stderr)
    end
  end

  describe '#with_log_tag' do
    it 'prefixes log lines with the tag and restores the previous tag', :aggregate_failures do
      allow(Time).to(receive(:now).and_return(Time.new(2026, 1, 2, 3, 4, 5)))
      expect { with_log_tag('api') { log('hello') } }
        .to(output("2026-01-02 03:04:05 [api] hello\n").to_stdout)
      expect { log('after') }
        .to(output("2026-01-02 03:04:05 after\n").to_stdout)
    end

    it 'tags stderr lines too' do
      allow(Time).to(receive(:now).and_return(Time.new(2026, 1, 2, 3, 4, 5)))
      expect { with_log_tag('grpc') { log_warn('oops') } }
        .to(output("2026-01-02 03:04:05 [grpc] oops\n").to_stderr)
    end
  end

  describe '#instance_names' do
    it 'splits, trims and de-duplicates the instance list' do
      expect(instance_names({ instance: 'api, grpc,,api,worker' })).to(eq(%w[api grpc worker]))
    end
  end

  describe '#collect_thread_outcomes' do
    let(:interrupted) { Queue.new                                         }
    let(:main)        { instance_double(Thread, alive?: false, join: nil) }
    let(:worker) do
      Thread.new do # rubocop:disable ThreadSafety/NewThread
        Thread.current.report_on_exception = false
        sleep
      rescue Interrupt
        interrupted << true
        raise
      end
    end

    before do
      allow(main).to(receive(:value).and_raise(Interrupt))
      Thread.pass until worker.status == 'sleep'
    end

    it 'interrupts the running threads and re-raises when the main thread is signalled', :aggregate_failures do
      expect { collect_thread_outcomes(instance_map(api: main, grpc: worker)) }
        .to(raise_error(Interrupt))
      expect(interrupted.size).to(eq(1))
    end
  end

  describe '#load_balanced_instance?' do
    it 'returns true for api' do
      expect(load_balanced_instance?('api')).to(be(true))
    end

    it 'returns true for grpc' do
      expect(load_balanced_instance?('grpc')).to(be(true))
    end

    it 'returns false for worker' do
      expect(load_balanced_instance?('worker')).to(be(false))
    end

    it 'returns false for scheduler' do
      expect(load_balanced_instance?('scheduler')).to(be(false))
    end
  end

  describe '#parameter_prefix_for' do
    it 'returns API in uppercase' do
      expect(parameter_prefix_for('api')).to(eq('API'))
    end

    it 'returns GRPC in uppercase' do
      expect(parameter_prefix_for('grpc')).to(eq('GRPC'))
    end

    it 'returns Worker capitalized' do
      expect(parameter_prefix_for('worker')).to(eq('Worker'))
    end

    it 'returns Scheduler capitalized' do
      expect(parameter_prefix_for('scheduler')).to(eq('Scheduler'))
    end
  end

  describe '#resolve_parameter_value' do
    let(:deploy) { build_deploy_context(ami_id: 'ami-12345678', options: { type: 't3.micro', spot_target_capacity: 50 }) }

    it 'resolves ImageId' do
      expect(resolve_parameter_value('APIImageId', deploy)).to(eq('ami-12345678'))
    end

    it 'resolves MinSize' do
      expect(resolve_parameter_value('APIMinSize', deploy)).to(eq('1'))
    end

    it 'resolves MaxSize' do
      expect(resolve_parameter_value('APIMaxSize', deploy)).to(eq('4'))
    end

    it 'resolves DesiredCapacity' do
      expect(resolve_parameter_value('APIDesiredCapacity', deploy)).to(eq('2'))
    end

    it 'resolves InstanceType' do
      expect(resolve_parameter_value('APIInstanceType', deploy)).to(eq('t3.micro'))
    end

    it 'resolves SpotTargetCapacity' do
      expect(resolve_parameter_value('SpotTargetCapacity', deploy)).to(eq('50'))
    end

    it 'returns nil for unknown key' do
      expect(resolve_parameter_value('Unknown', deploy)).to(be_nil)
    end

    it 'returns nil for SpotTargetCapacity when not set' do
      expect(resolve_parameter_value('SpotTargetCapacity', build_deploy_context(options: {}))).to(be_nil)
    end
  end

  describe '#extract_subnet_number' do
    it 'extracts subnet number from stack name' do
      expect(extract_subnet_number('beta1-StackInstances-abc')).to(eq(1))
    end

    it 'extracts subnet number from DR environment stack name' do
      expect(extract_subnet_number('beta3-StackInstances-abc')).to(eq(3))
    end

    it 'extracts multi-digit subnet number' do
      expect(extract_subnet_number('prod12-StackInstances-abc')).to(eq(12))
    end

    it 'raises error when no digits in first segment' do
      expect { extract_subnet_number('beta-StackInstances-abc') }
        .to(raise_error(RuntimeError, "Unable to extract subnet number from stack name 'beta-StackInstances-abc'"))
    end
  end

  describe '#find_standalone_instance' do
    let(:ec2)     { Aws::EC2::Resource.new(stub_responses: true) }
    let(:options) { { instance: 'api', environment: 'beta' }     }

    context 'when matching instance found' do
      before { ec2.client.stub_responses(:describe_instances, build_instance_response('i-abc123', 'api-beta1-standalone')) }

      it 'returns instance id and name', :aggregate_failures do
        instance_id, instance_name = find_standalone_instance(ec2, options)
        expect(instance_id).to(eq('i-abc123'))
        expect(instance_name).to(eq('api-beta1-standalone'))
      end
    end

    context 'when no matching instance found' do
      before { ec2.client.stub_responses(:describe_instances, build_instance_response('i-xyz789', 'worker-prod1-standalone')) }

      it 'raises an error' do
        expect { find_standalone_instance(ec2, options) }
          .to(raise_error(RuntimeError, 'Unable to find standalone instance'))
      end
    end

    context 'when instance is terminated' do
      before { ec2.client.stub_responses(:describe_instances, build_instance_response('i-abc123', 'api-beta1-standalone', state_code: 48, state_name: 'terminated')) }

      it 'raises an error' do
        expect { find_standalone_instance(ec2, options) }
          .to(raise_error(RuntimeError, 'Unable to find standalone instance'))
      end
    end

    context 'when other environments and instances share the name prefix' do
      before { ec2.client.stub_responses(:describe_instances, build_instances_response(%w[api-prod12-standalone apiworker-prod1-standalone api-preprod1-standalone api-prod1-standalone])) }

      it 'returns only the exact match' do
        expect(find_standalone_instance(ec2, { instance: 'api', environment: 'prod1' })).to(eq(%w[i-3 api-prod1-standalone]))
      end
    end

    context 'when several subnets match the environment' do
      before { ec2.client.stub_responses(:describe_instances, build_instances_response(%w[api-beta1-standalone api-beta3-standalone])) }

      it 'raises an error listing the matches' do
        expect { find_standalone_instance(ec2, options) }
          .to(raise_error(RuntimeError, 'Multiple standalone instances match: api-beta1-standalone, api-beta3-standalone'))
      end
    end
  end

  describe '#create_ami' do
    let(:ec2) { Aws::EC2::Resource.new(stub_responses: true) }
    let(:options) { { instance: 'api' } }

    before do
      ec2.client.stub_responses(:create_image, { image_id: 'ami-new123' })
      ec2.client.stub_responses(:describe_images, { images: [{ state: 'available', image_id: 'ami-new123' }] })
    end

    it 'creates an AMI and returns image_id' do
      result = create_ami(ec2, 'i-abc123', 'api-beta1-standalone', options)
      expect(result).to(eq('ami-new123'))
    end

    it 'waits longer for a worker image' do
      allow(self).to(receive(:poll_until).and_call_original)
      create_ami(ec2, 'i-abc123', 'worker-beta1-standalone', { instance: 'worker' })
      expect(self).to(have_received(:poll_until).with(hash_including(max_attempts: WORKER_AMI_MAX_POLL_ATTEMPTS)))
    end

    it 'uses the standard wait for other images' do
      allow(self).to(receive(:poll_until).and_call_original)
      create_ami(ec2, 'i-abc123', 'api-beta1-standalone', options)
      expect(self).to(have_received(:poll_until).with(hash_including(max_attempts: AMI_MAX_POLL_ATTEMPTS)))
    end

    it 'reads only the created image' do
      allow(ec2.client).to(receive(:describe_images).and_call_original)
      create_ami(ec2, 'i-abc123', 'api-beta1-standalone', options)
      expect(ec2.client).to(have_received(:describe_images).with({ image_ids: ['ami-new123'] }))
    end

    context 'when the image creation fails' do
      before { ec2.client.stub_responses(:describe_images, { images: [{ state: 'failed', image_id: 'ami-new123', state_reason: { code: 'Client.InternalError', message: 'snapshot failed' } }] }) }

      it 'raises with the image state reason' do
        expect { create_ami(ec2, 'i-abc123', 'api-beta1-standalone', options) }
          .to(raise_error(RuntimeError, 'Image ami-new123 creation failed: snapshot failed'))
      end

      it 'raises without a reason when the image reports none' do
        ec2.client.stub_responses(:describe_images, { images: [{ state: 'failed', image_id: 'ami-new123' }] })
        expect { create_ami(ec2, 'i-abc123', 'api-beta1-standalone', options) }
          .to(raise_error(RuntimeError, 'Image ami-new123 creation failed'))
      end
    end
  end

  describe '#find_auto_scaling_group' do
    let(:asg_resources) { Aws::AutoScaling::Resource.new(stub_responses: true) }
    let(:stack_name)    { 'beta1-StackInstances-ABC'                           }
    let(:options)       { { environment: 'beta', instance: 'api' }             }

    context 'when matching ASG exists' do
      before { asg_resources.client.stub_responses(:describe_auto_scaling_groups, build_asg_data('beta1-StackInstances-ABC-api-XYZ')) }

      it 'returns ASG details', :aggregate_failures do
        result = find_auto_scaling_group(asg_resources, stack_name, options)
        expect(result[:name]).to(eq('beta1-StackInstances-ABC-api-XYZ'))
        expect(result[:desired_capacity]).to(eq(2))
        expect(result[:min_size]).to(eq(1))
        expect(result[:max_size]).to(eq(4))
      end
    end

    context 'when no matching ASG exists' do
      before { asg_resources.client.stub_responses(:describe_auto_scaling_groups, build_asg_data('prod1-StackInstances-DEF-worker-XYZ')) }

      it 'raises an error' do
        expect { find_auto_scaling_group(asg_resources, stack_name, options) }
          .to(raise_error(RuntimeError, 'Unable to find auto scaling group'))
      end
    end

    context 'when other stacks and instances share the name prefix' do
      before do
        names = %w[beta12-StackInstances-ABC-api-XYZ beta1-StackInstances-OTHER-api-XYZ beta1-StackInstances-ABC-apiworker-XYZ beta1-StackInstances-ABC-api-XYZ]
        asg_resources.client.stub_responses(:describe_auto_scaling_groups, build_asg_list(names))
      end

      it 'returns the ASG that belongs to the discovered stack' do
        expect(find_auto_scaling_group(asg_resources, stack_name, options)[:name]).to(eq('beta1-StackInstances-ABC-api-XYZ'))
      end
    end

    context 'when several ASGs match' do
      before { asg_resources.client.stub_responses(:describe_auto_scaling_groups, build_asg_list(%w[beta1-StackInstances-ABC-api-ONE beta1-StackInstances-ABC-api-TWO])) }

      it 'raises an error listing the matches' do
        expect { find_auto_scaling_group(asg_resources, stack_name, options) }
          .to(raise_error(RuntimeError, 'Multiple auto scaling groups match: beta1-StackInstances-ABC-api-ONE, beta1-StackInstances-ABC-api-TWO'))
      end
    end
  end

  describe '#find_target_group' do
    let(:elb)        { Aws::ElasticLoadBalancingV2::Client.new(stub_responses: true) }
    let(:stack_name) { 'beta1-StackInstances-ABC'                                    }

    context 'with api instance' do
      before { elb.stub_responses(:describe_target_groups, build_target_group_list(%w[beta1-443])) }

      it 'finds target group' do
        expect(find_target_group(elb, stack_name, { instance: 'api' })).to(eq('arn:aws:tg/beta1-443'))
      end
    end

    context 'with grpc instance' do
      before { elb.stub_responses(:describe_target_groups, build_target_group_list(%w[beta1-443 beta1-8443-HTTP2])) }

      it 'finds target group' do
        expect(find_target_group(elb, stack_name, { instance: 'grpc' })).to(eq('arn:aws:tg/beta1-8443-HTTP2'))
      end
    end

    context 'with DR environment' do
      before { elb.stub_responses(:describe_target_groups, build_target_group_list(%w[beta1-443 beta3-443])) }

      it 'finds target group for DR environment' do
        expect(find_target_group(elb, 'beta3-StackInstances-XYZ', { instance: 'api' })).to(eq('arn:aws:tg/beta3-443'))
      end
    end

    context 'when another subnet shares the name prefix' do
      before { elb.stub_responses(:describe_target_groups, build_target_group_list(%w[beta12-443 beta1-443])) }

      it 'returns only the exact match' do
        expect(find_target_group(elb, stack_name, { instance: 'api' })).to(eq('arn:aws:tg/beta1-443'))
      end
    end

    context 'when several target groups match' do
      before { elb.stub_responses(:describe_target_groups, build_target_group_list(%w[beta1-80 beta1-443])) }

      it 'raises an error listing the matches' do
        expect { find_target_group(elb, stack_name, { instance: 'api' }) }
          .to(raise_error(RuntimeError, 'Multiple load balancer target groups match: beta1-80, beta1-443'))
      end
    end

    context 'when no target group found' do
      before { elb.stub_responses(:describe_target_groups, { target_groups: [] }) }

      it 'raises an error' do
        expect { find_target_group(elb, stack_name, { instance: 'api' }) }
          .to(raise_error(RuntimeError, 'Unable to find load balancer target group'))
      end
    end
  end

  describe '#find_cloudformation_stack' do
    let(:cfn)     { Aws::CloudFormation::Client.new(stub_responses: true) }
    let(:options) { { environment: 'beta' }                               }

    context 'when matching stack exists' do
      before { cfn.stub_responses(:list_stacks, build_stack_list(%w[beta1-StackInstances-abc])) }

      it 'returns stack name' do
        expect(find_cloudformation_stack(cfn, options)).to(eq('beta1-StackInstances-abc'))
      end
    end

    context 'when matching DR stack exists' do
      before { cfn.stub_responses(:list_stacks, build_stack_list(%w[beta1-StackInstances-abc beta3-StackInstances-xyz])) }

      it 'returns DR stack name' do
        expect(find_cloudformation_stack(cfn, { environment: 'beta3' })).to(eq('beta3-StackInstances-xyz'))
      end
    end

    context 'when no stack found' do
      before { cfn.stub_responses(:list_stacks, { stack_summaries: [] }) }

      it 'raises an error' do
        expect { find_cloudformation_stack(cfn, options) }
          .to(raise_error(RuntimeError, 'Unable to find cloudformation stack'))
      end
    end

    context 'when matching stack is on a later page' do
      before { cfn.stub_responses(:list_stacks, [build_stack_list(%w[other1-StackInstances-abc]).merge(next_token: 'page2'), build_stack_list(%w[beta1-StackInstances-abc])]) }

      it 'scans past the first page to find the stack' do
        expect(find_cloudformation_stack(cfn, options)).to(eq('beta1-StackInstances-abc'))
      end
    end

    context 'when other environments share the name prefix' do
      before { cfn.stub_responses(:list_stacks, build_stack_list(%w[prod12-StackInstances-abc preprod1-StackInstances-abc prod1-StackDatabases-abc prod1-StackInstances-abc])) }

      it 'returns only the exact match' do
        expect(find_cloudformation_stack(cfn, { environment: 'prod1' })).to(eq('prod1-StackInstances-abc'))
      end
    end

    context 'when several subnets match the environment' do
      before { cfn.stub_responses(:list_stacks, build_stack_list(%w[beta1-StackInstances-abc beta3-StackInstances-xyz])) }

      it 'raises an error listing the matches' do
        expect { find_cloudformation_stack(cfn, options) }
          .to(raise_error(RuntimeError, 'Multiple cloudformation stacks match: beta1-StackInstances-abc, beta3-StackInstances-xyz'))
      end
    end
  end

  describe '#find_matching_distribution' do
    let(:cloudfront) { Aws::CloudFront::Client.new(stub_responses: true) }

    context 'when matching distribution exists' do
      before { cloudfront.stub_responses(:list_distributions, build_distribution_list([build_distribution_item])) }

      it 'returns the distribution' do
        expect(find_matching_distribution(cloudfront, 'beta').id).to(eq('DIST123'))
      end
    end

    context 'when no distribution matches' do
      before do
        item = build_distribution_item(id: 'DIST456', arn: 'arn:aws:cloudfront::123:distribution/DIST456', domain_name: 'd456.cloudfront.net', aliases: { quantity: 1, items: ['prod.example.com'] })
        cloudfront.stub_responses(:list_distributions, build_distribution_list([item]))
      end

      it 'returns nil' do
        expect(find_matching_distribution(cloudfront, 'beta')).to(be_nil)
      end
    end

    context 'when an alias only contains the environment as a substring' do
      before do
        item = build_distribution_item(id: 'DIST456', arn: 'arn:aws:cloudfront::123:distribution/DIST456', domain_name: 'd456.cloudfront.net', aliases: { quantity: 1, items: ['search.example.com'] })
        cloudfront.stub_responses(:list_distributions, build_distribution_list([item]))
      end

      it 'does not match on the substring' do
        expect(find_matching_distribution(cloudfront, 'rc')).to(be_nil)
      end
    end

    context 'when the alias equals the environment' do
      before do
        item = build_distribution_item(aliases: { quantity: 1, items: ['rc'] })
        cloudfront.stub_responses(:list_distributions, build_distribution_list([item]))
      end

      it 'returns the distribution' do
        expect(find_matching_distribution(cloudfront, 'rc').id).to(eq('DIST123'))
      end
    end

    context 'when multiple distributions match the environment' do
      before do
        item1 = build_distribution_item(id: 'DIST1', arn: 'arn:aws:cloudfront::123:distribution/DIST1', domain_name: 'd1.cloudfront.net', aliases: { quantity: 1, items: ['rc.example.com'] })
        item2 = build_distribution_item(id: 'DIST2', arn: 'arn:aws:cloudfront::123:distribution/DIST2', domain_name: 'd2.cloudfront.net', aliases: { quantity: 1, items: ['rc.example.org'] })
        cloudfront.stub_responses(:list_distributions, build_distribution_list([item1, item2]))
      end

      it 'raises an error' do
        expect { find_matching_distribution(cloudfront, 'rc') }
          .to(raise_error(RuntimeError, /Multiple cloudfront distributions match environment 'rc'/))
      end
    end

    context 'when matching distribution is on a later page' do
      before do
        first = build_distribution_item(id: 'DIST456', arn: 'arn:aws:cloudfront::123:distribution/DIST456', domain_name: 'd456.cloudfront.net', aliases: { quantity: 1, items: ['prod.example.com'] })
        page1 = build_distribution_list([first], is_truncated: true, next_marker: 'DIST456')
        page2 = build_distribution_list([build_distribution_item])
        cloudfront.stub_responses(:list_distributions, [page1, page2])
      end

      it 'scans past the first page to find the distribution' do
        expect(find_matching_distribution(cloudfront, 'beta').id).to(eq('DIST123'))
      end
    end
  end

  describe '#update_ssm_parameters' do
    let(:ssm) { Aws::SSM::Client.new(stub_responses: true) }

    before do
      allow(Aws::SSM::Client).to(receive(:new).and_return(ssm))
      allow(ssm).to(receive(:put_parameter).and_call_original)
    end

    context 'when parameter matches a known key' do
      it 'updates matching parameters via SSM' do
        parameter = instance_double(Aws::CloudFormation::Types::Parameter, parameter_key: 'APIImageId', parameter_value: nil, use_previous_value: nil)
        allow(parameter).to(receive(:parameter_value=))
        allow(parameter).to(receive(:use_previous_value=))
        update_ssm_parameters(build_deploy_context(parameters: [parameter], ami_id: 'ami-12345678'))
        expect(ssm).to(have_received(:put_parameter).with(hash_including(value: 'ami-12345678')))
      end
    end

    context 'when parameter is a known CFN secret' do
      it 'does not call put_parameter on the secret' do
        parameter = instance_double(Aws::CloudFormation::Types::Parameter, parameter_key: 'DbPassword')
        update_ssm_parameters(build_deploy_context(parameters: [parameter], ami_id: 'ami-12345678'))
        expect(ssm).not_to(have_received(:put_parameter))
      end
    end
  end

  describe '#mark_cfn_secrets_for_previous_value!' do
    let(:secret)      { instance_double(Aws::CloudFormation::Types::Parameter, parameter_key: 'DbPassword') }
    let(:no_echo)     { instance_double(Aws::CloudFormation::Types::Parameter, parameter_key: 'StripeSecret', parameter_value: '****')  }
    let(:non_secret)  { instance_double(Aws::CloudFormation::Types::Parameter, parameter_key: 'APIImageId', parameter_value: 'ami-old') }
    let(:masked)      { instance_double(Aws::CloudFormation::Types::Parameter, parameter_key: 'UnlistedToken', parameter_value: '****') }

    before do
      [secret, no_echo, non_secret, masked].each do |parameter|
        allow(parameter).to(receive(:parameter_value=))
        allow(parameter).to(receive(:use_previous_value=))
      end
    end

    it 'marks each known secret for previous-value reuse', :aggregate_failures do
      mark_cfn_secrets_for_previous_value!([secret, non_secret], [])
      expect(secret).to(have_received(:parameter_value=).with(nil))
      expect(secret).to(have_received(:use_previous_value=).with(true))
    end

    it 'marks a NoEcho parameter absent from the known list', :aggregate_failures do
      mark_cfn_secrets_for_previous_value!([no_echo, non_secret], %w[StripeSecret])
      expect(no_echo).to(have_received(:use_previous_value=).with(true))
      expect(non_secret).not_to(have_received(:use_previous_value=))
    end

    it 'leaves ordinary parameters alone' do
      mark_cfn_secrets_for_previous_value!([secret, no_echo, non_secret], %w[StripeSecret])
      expect(non_secret).not_to(have_received(:parameter_value=))
    end

    it 'marks a masked parameter even when its key was not discovered', :aggregate_failures do
      mark_cfn_secrets_for_previous_value!([masked, non_secret], [])
      expect(masked).to(have_received(:parameter_value=).with(nil))
      expect(masked).to(have_received(:use_previous_value=).with(true))
      expect(non_secret).not_to(have_received(:use_previous_value=))
    end
  end

  describe '#fetch_no_echo_parameter_keys' do
    let(:cfn) { Aws::CloudFormation::Client.new(stub_responses: true) }

    it 'returns only the parameters the template marks NoEcho' do
      cfn.stub_responses(
        :get_template_summary,
        { parameters: [{ parameter_key: 'StripeSecret', no_echo: true }, { parameter_key: 'APIImageId', no_echo: false }] }
      )
      expect(fetch_no_echo_parameter_keys(cfn, 'api-stack')).to(eq(%w[StripeSecret]))
    end

    it 'raises when the summary cannot be read' do
      cfn.stub_responses(:get_template_summary, 'Throttling')
      expect { fetch_no_echo_parameter_keys(cfn, 'api-stack') }
        .to(raise_error(Aws::CloudFormation::Errors::Throttling))
    end
  end

  describe '#wait_for_healthy_instances' do
    let(:elb) { Aws::ElasticLoadBalancingV2::Client.new(stub_responses: true) }

    before { allow(self).to(receive(:sleep)) }

    context 'when targets become healthy' do
      before do
        unhealthy = { target_health_descriptions: [{ target: { id: 'i-1' }, target_health: { state: 'healthy' } }, { target: { id: 'i-2' }, target_health: { state: 'unhealthy' } }] }
        healthy = { target_health_descriptions: [{ target: { id: 'i-1' }, target_health: { state: 'healthy' } }, { target: { id: 'i-2' }, target_health: { state: 'healthy' } }] }
        elb.stub_responses(:describe_target_health, [unhealthy, healthy])
      end

      it 'waits until all targets are healthy' do
        wait_for_healthy_instances(elb, 'arn:aws:tg/test')
        expect(self).to(have_received(:sleep).with(POLL_INTERVAL).once)
      end
    end

    context 'when targets never become healthy' do
      before do
        unhealthy = { target_health_descriptions: [{ target: { id: 'i-1' }, target_health: { state: 'unhealthy' } }] }
        elb.stub_responses(:describe_target_health, unhealthy)
      end

      it 'raises after max attempts' do
        stub_const('MAX_POLL_ATTEMPTS', 2)
        expect { wait_for_healthy_instances(elb, 'arn:aws:tg/test') }
          .to(raise_error(RuntimeError, /Timed out waiting for healthy instances/))
      end
    end

    context 'when no targets are registered' do
      before { elb.stub_responses(:describe_target_health, { target_health_descriptions: [] }) }

      it 'does not treat an empty target group as healthy' do
        stub_const('MAX_POLL_ATTEMPTS', 2)
        expect { wait_for_healthy_instances(elb, 'arn:aws:tg/test') }
          .to(raise_error(RuntimeError, /Timed out waiting for healthy instances/))
      end
    end

    context 'when targets register after the group was empty' do
      before do
        empty = { target_health_descriptions: [] }
        healthy = { target_health_descriptions: [{ target: { id: 'i-1' }, target_health: { state: 'healthy' } }] }
        elb.stub_responses(:describe_target_health, [empty, healthy])
      end

      it 'keeps polling until registered targets are healthy' do
        wait_for_healthy_instances(elb, 'arn:aws:tg/test')
        expect(self).to(have_received(:sleep).with(POLL_INTERVAL).once)
      end

      it 'logs that no targets are registered' do
        expect { wait_for_healthy_instances(elb, 'arn:aws:tg/test') }
          .to(output(/No targets registered yet/).to_stdout)
      end
    end
  end

  describe '#wait_for_asg_instance_count' do
    let(:asg_client) { Aws::AutoScaling::Client.new(stub_responses: true) }

    before { allow(self).to(receive(:sleep)) }

    context 'when instance count reaches target' do
      before do
        first = build_asg_data('test-asg', instances: [build_asg_instance('i-1')])
        second = build_asg_data('test-asg', instances: [build_asg_instance('i-1'), build_asg_instance('i-2')])
        asg_client.stub_responses(:describe_auto_scaling_groups, [first, second])
      end

      it 'waits until count matches' do
        wait_for_asg_instance_count(asg_client, 'test-asg', 2, direction: :up)
        expect(self).to(have_received(:sleep).with(POLL_INTERVAL).once)
      end
    end

    context 'when scaling up and the ASG overshoots the target' do
      before do
        overshoot = build_asg_data('test-asg', instances: %w[i-1 i-2 i-3].map { |id| build_asg_instance(id) })
        asg_client.stub_responses(:describe_auto_scaling_groups, overshoot)
      end

      it 'returns on the first poll' do
        wait_for_asg_instance_count(asg_client, 'test-asg', 2, direction: :up)
        expect(self).not_to(have_received(:sleep))
      end
    end

    context 'when scaling up and an instance is still pending' do
      before do
        pending = build_asg_data('test-asg', instances: [build_asg_instance('i-1'), build_asg_instance('i-2', lifecycle_state: 'Pending')])
        ready = build_asg_data('test-asg', instances: [build_asg_instance('i-1'), build_asg_instance('i-2')])
        asg_client.stub_responses(:describe_auto_scaling_groups, [pending, ready])
      end

      it 'waits until the pending instance is in service' do
        wait_for_asg_instance_count(asg_client, 'test-asg', 2, direction: :up)
        expect(self).to(have_received(:sleep).with(POLL_INTERVAL).once)
      end
    end

    context 'when scaling down and the ASG undershoots the target' do
      before { asg_client.stub_responses(:describe_auto_scaling_groups, build_asg_data('test-asg', instances: [build_asg_instance('i-1')])) }

      it 'returns on the first poll' do
        wait_for_asg_instance_count(asg_client, 'test-asg', 2, direction: :down)
        expect(self).not_to(have_received(:sleep))
      end
    end

    context 'when scaling down and the extra instances are terminating' do
      before do
        states = %w[Terminating Terminating:Wait Terminating:Proceed Terminated]
        instances = [build_asg_instance('i-0')] + states.each_with_index.map { |state, index| build_asg_instance("i-#{index + 1}", lifecycle_state: state) }
        asg_client.stub_responses(:describe_auto_scaling_groups, build_asg_data('test-asg', instances: instances))
      end

      it 'treats terminating instances as gone' do
        wait_for_asg_instance_count(asg_client, 'test-asg', 1, direction: :down)
        expect(self).not_to(have_received(:sleep))
      end
    end

    context 'when scaling down and an instance is still in service' do
      before do
        extra = build_asg_data('test-asg', instances: [build_asg_instance('i-1'), build_asg_instance('i-2')])
        down = build_asg_data('test-asg', instances: [build_asg_instance('i-1'), build_asg_instance('i-2', lifecycle_state: 'Terminating:Wait')])
        asg_client.stub_responses(:describe_auto_scaling_groups, [extra, down])
      end

      it 'waits until the instance starts terminating' do
        wait_for_asg_instance_count(asg_client, 'test-asg', 1, direction: :down)
        expect(self).to(have_received(:sleep).with(POLL_INTERVAL).once)
      end
    end

    context 'when direction is invalid' do
      it 'raises an argument error' do
        expect { wait_for_asg_instance_count(asg_client, 'test-asg', 2, direction: :sideways) }
          .to(raise_error(ArgumentError, /direction/))
      end
    end

    context 'when ASG cannot be described' do
      before { asg_client.stub_responses(:describe_auto_scaling_groups, { auto_scaling_groups: [] }) }

      it 'raises an error' do
        expect { wait_for_asg_instance_count(asg_client, 'missing-asg', 2, direction: :up) }
          .to(raise_error(RuntimeError, /Unable to describe ASG/))
      end
    end

    context 'when instance count never reaches target' do
      before do
        stuck = build_asg_data('test-asg', instances: [build_asg_instance('i-1')])
        asg_client.stub_responses(:describe_auto_scaling_groups, stuck)
      end

      it 'raises after max attempts' do
        stub_const('MAX_POLL_ATTEMPTS', 2)
        expect { wait_for_asg_instance_count(asg_client, 'test-asg', 3, direction: :up) }
          .to(raise_error(RuntimeError, /Timed out waiting for ASG/))
      end
    end
  end

  describe '#wait_for_stack_update' do
    let(:cfn) { Aws::CloudFormation::Client.new(stub_responses: true) }

    before { allow(self).to(receive(:sleep)) }

    context 'when update completes' do
      before do
        cfn.stub_responses(
          :describe_stacks,
          [
            { stacks: [{ stack_name: 'test', stack_status: 'UPDATE_IN_PROGRESS', creation_time: Time.now }] },
            { stacks: [{ stack_name: 'test', stack_status: 'UPDATE_COMPLETE', creation_time: Time.now }] }
          ]
        )
      end

      it 'waits until stack update is complete' do
        wait_for_stack_update(cfn, 'test')
        expect(self).to(have_received(:sleep).with(POLL_INTERVAL).once)
      end
    end

    context 'when new stack events are emitted' do
      def stack_event(id, logical_id, status, reason = nil)
        { stack_id: 'test', event_id: id, stack_name: 'test', logical_resource_id: logical_id, resource_type: 'AWS::AutoScaling::AutoScalingGroup', resource_status: status, resource_status_reason: reason, timestamp: Time.now }
      end

      before do
        allow(self).to(receive(:log))
        cfn.stub_responses(
          :describe_stack_events,
          [
            { stack_events: [stack_event('e2', 'API', 'UPDATE_IN_PROGRESS', 'Rolling update'), stack_event('e1', 'OldResource', 'UPDATE_COMPLETE')] },
            { stack_events: [stack_event('e3', 'API', 'UPDATE_COMPLETE'), stack_event('e2', 'API', 'UPDATE_IN_PROGRESS', 'Rolling update'), stack_event('e1', 'OldResource', 'UPDATE_COMPLETE')] }
          ]
        )
        cfn.stub_responses(
          :describe_stacks,
          [
            { stacks: [{ stack_name: 'test', stack_status: 'UPDATE_IN_PROGRESS', creation_time: Time.now }] },
            { stacks: [{ stack_name: 'test', stack_status: 'UPDATE_COMPLETE', creation_time: Time.now }] }
          ]
        )
      end

      it 'logs each event once, oldest first, skipping events before the update', :aggregate_failures do
        wait_for_stack_update(cfn, 'test', 'e1')
        expect(self).to(have_received(:log).with('Stack event: API (AWS::AutoScaling::AutoScalingGroup) UPDATE_IN_PROGRESS: Rolling update').once.ordered)
        expect(self).to(have_received(:log).with('Stack event: API (AWS::AutoScaling::AutoScalingGroup) UPDATE_COMPLETE').once.ordered)
        expect(self).not_to(have_received(:log).with(/OldResource/))
      end
    end

    context 'when update fails with a reason' do
      before do
        cfn.stub_responses(
          :describe_stacks,
          { stacks: [{ stack_name: 'test', stack_status: 'UPDATE_ROLLBACK_COMPLETE', stack_status_reason: 'Resource creation cancelled', creation_time: Time.now }] }
        )
      end

      it 'raises an error with the stack name, status and reason' do
        expect { wait_for_stack_update(cfn, 'test') }
          .to(raise_error(RuntimeError, 'Stack test update failed with status UPDATE_ROLLBACK_COMPLETE: Resource creation cancelled'))
      end
    end

    context 'when update fails without a reason' do
      before { cfn.stub_responses(:describe_stacks, { stacks: [{ stack_name: 'test', stack_status: 'UPDATE_FAILED', creation_time: Time.now }] }) }

      it 'raises an error with the stack name and status' do
        expect { wait_for_stack_update(cfn, 'test') }
          .to(raise_error(RuntimeError, 'Stack test update failed with status UPDATE_FAILED'))
      end
    end

    context 'when stack cannot be described' do
      before { cfn.stub_responses(:describe_stacks, { stacks: [] }) }

      it 'raises an error' do
        expect { wait_for_stack_update(cfn, 'test') }
          .to(raise_error(RuntimeError, /Unable to describe stack/))
      end
    end

    context 'when stack update never completes' do
      before do
        cfn.stub_responses(:describe_stacks, { stacks: [{ stack_name: 'test', stack_status: 'UPDATE_IN_PROGRESS', creation_time: Time.now }] })
      end

      it 'raises after max attempts' do
        stub_const('MAX_POLL_ATTEMPTS', 2)
        expect { wait_for_stack_update(cfn, 'test') }
          .to(raise_error(RuntimeError, /Timed out waiting for stack/))
      end
    end
  end

  describe '#update_cloudformation_stack' do
    let(:cfn) { Aws::CloudFormation::Client.new(stub_responses: true) }

    before do
      allow(self).to(receive(:sleep))
      allow(cfn).to(receive(:update_stack).and_call_original)
      cfn.stub_responses(:describe_stacks, { stacks: [{ stack_name: 'test-stack', stack_status: 'UPDATE_COMPLETE', creation_time: Time.now }] })
    end

    it 'updates the stack and waits for completion', :aggregate_failures do
      expect(update_cloudformation_stack(cfn, [build_deploy_context])).to(eq(:updated))
      expect(cfn).to(have_received(:update_stack).with(hash_including(stack_name: 'test-stack')))
    end

    it 'updates the stack once and names every image when several instances are deployed', :aggregate_failures do
      grpc = DeployContext.new(options: {}, asg: {}, ami_id: 'ami-grpc', stack: { stack_name: 'test-stack', parameters: [], prefix: 'GRPC', ssm_prefix: '/beta/1' })
      expect { update_cloudformation_stack(cfn, [build_deploy_context(ami_id: 'ami-api'), grpc]) }
        .to(output(/with APIImageId ami-api, GRPCImageId ami-grpc\.\.\./).to_stdout)
      expect(cfn).to(have_received(:update_stack).once)
    end

    context 'when ValidationError is no updates to be performed' do
      before { allow(cfn).to(receive(:update_stack).and_raise(Aws::CloudFormation::Errors::ValidationError.new(nil, 'No updates are to be performed'))) }

      it 'returns :no_updates and reports the stop reason on stderr', :aggregate_failures do
        expect { expect(update_cloudformation_stack(cfn, [build_deploy_context])).to(eq(:no_updates)) }
          .to(output(/Nothing to update in stack .*No updates are to be performed/).to_stderr)
      end
    end

    context 'when ValidationError is a genuine error' do
      before { allow(cfn).to(receive(:update_stack).and_raise(Aws::CloudFormation::Errors::ValidationError.new(nil, 'Template validation failed'))) }

      it 're-raises the validation error' do
        expect { update_cloudformation_stack(cfn, [build_deploy_context]) }
          .to(raise_error(Aws::CloudFormation::Errors::ValidationError, 'Template validation failed'))
      end
    end
  end

  describe '#resolve_capacity_factors' do
    it 'returns asg_increase=1, asg_multiplier=2 for beta', :aggregate_failures do
      result = resolve_capacity_factors({ environment: 'beta' })
      expect(result[:asg_increase]).to(eq(1))
      expect(result[:asg_multiplier]).to(eq(2))
    end

    it 'returns asg_increase=3 for prod environments' do
      expect(resolve_capacity_factors({ environment: 'prod1' })[:asg_increase]).to(eq(3))
    end

    it 'overrides to asg_increase=0, asg_multiplier=1 when preserve_desired_capacity', :aggregate_failures do
      result = resolve_capacity_factors({ environment: 'prod1', preserve_desired_capacity: true })
      expect(result[:asg_increase]).to(eq(0))
      expect(result[:asg_multiplier]).to(eq(1))
    end
  end

  describe '#compute_asg_capacity_plan' do
    it 'computes new_capacity = (desired * multiplier) + increase' do
      asg = { desired_capacity: 4, max_size: 10 }
      expect(compute_asg_capacity_plan(asg, asg_increase: 1, asg_multiplier: 2)[:new_capacity]).to(eq(9))
    end

    it 'returns new_max=nil when max_size already exceeds new_capacity' do
      asg = { desired_capacity: 2, max_size: 20 }
      expect(compute_asg_capacity_plan(asg, asg_increase: 1, asg_multiplier: 2)[:new_max]).to(be_nil)
    end

    it 'returns scaled new_max when current max_size is below new_capacity' do
      asg = { desired_capacity: 4, max_size: 4 }
      expect(compute_asg_capacity_plan(asg, asg_increase: 1, asg_multiplier: 2)[:new_max]).to(eq(9))
    end
  end

  describe '#resolve_ami_ids' do
    let(:ec2)         { Aws::EC2::Resource.new(stub_responses: true)                                   }
    let(:standalones) { %w[api grpc].to_h { |name| [name, ["i-#{name}", "#{name}-beta1-standalone"]] } }

    before do
      allow($stdin).to(receive(:tty?).and_return(false))
      allow(self).to(receive(:create_ami)) { |_ec2, instance_id, _name, _options| "ami-#{instance_id}" }
    end

    it 'returns the supplied --ami without creating an image', :aggregate_failures do
      expect(resolve_ami_ids(nil, %w[api], {}, { ami: 'ami-supplied' })).to(eq(instance_map(api: 'ami-supplied')))
      expect(self).not_to(have_received(:create_ami))
    end

    it 'creates an AMI from the standalone instance' do
      expect(resolve_ami_ids(ec2, %w[api], standalones, { environment: 'beta1' })).to(eq(instance_map(api: 'ami-i-api')))
    end

    it 'creates one AMI per instance' do
      ami_ids = nil
      capture_stdout { ami_ids = resolve_ami_ids(ec2, %w[api grpc], standalones, { environment: 'beta1' }) }
      expect(ami_ids).to(eq(instance_map(api: 'ami-i-api', grpc: 'ami-i-grpc')))
    end

    it 'passes per-instance options to the AMI creation' do
      capture_stdout { resolve_ami_ids(ec2, %w[api grpc], standalones, { environment: 'beta1', instance: 'api,grpc' }) }
      expect(self).to(have_received(:create_ami).with(ec2, 'i-grpc', 'grpc-beta1-standalone', hash_including(instance: 'grpc')))
    end

    it 'reports every AMI that succeeded' do
      expect { resolve_ami_ids(ec2, %w[api grpc], standalones, { environment: 'beta1' }) }
        .to(output(/AMI creation for api: OK.*AMI creation for grpc: OK/m).to_stdout)
    end

    context 'when the AMIs are created' do
      let(:started) { Queue.new }

      before do
        allow(self).to(receive(:create_ami)) do |_ec2, instance_id, _name, _options|
          started << instance_id
          Timeout.timeout(2) { sleep(0.01) until started.size == 2 }
          "ami-#{instance_id}"
        end
      end

      it 'creates them concurrently' do
        expect(capture_stdout { resolve_ami_ids(ec2, %w[api grpc], standalones, { environment: 'beta1' }) })
          .to(include('AMI creation for grpc: OK'))
      end
    end

    context 'when one AMI fails' do
      before { allow(self).to(receive(:create_ami)) { |_ec2, instance_id, _name, _options| instance_id == 'i-grpc' ? raise('snapshot failed') : "ami-#{instance_id}" } }

      it 'raises after every AMI finished', :aggregate_failures do
        expect { capture_stdout { resolve_ami_ids(ec2, %w[api grpc], standalones, { environment: 'beta1' }) } }
          .to(raise_error(RuntimeError, 'AMI creation failed for: grpc').and(output(/\[grpc\] .*AMI creation for grpc: FAILED - snapshot failed/m).to_stderr))
        expect(self).to(have_received(:create_ami).twice)
      end
    end
  end

  describe '#discover_cfn_stack_context' do
    let(:cfn) { Aws::CloudFormation::Client.new(stub_responses: true) }

    before do
      cfn.stub_responses(:list_stacks, { stack_summaries: [{ stack_name: 'beta1-StackInstances-x', stack_status: 'UPDATE_COMPLETE', creation_time: Time.now }] })
      cfn.stub_responses(:describe_stacks, { stacks: [{ stack_name: 'beta1-StackInstances-x', stack_status: 'UPDATE_COMPLETE', creation_time: Time.now, parameters: [{ parameter_key: 'APIImageId', parameter_value: 'ami-old' }] }] })
    end

    it 'returns environment, subnet, prefix and ssm_prefix derived from the stack name' do
      ctx = discover_cfn_stack_context(cfn, { instance: 'api', environment: 'beta1' })
      expect(ctx).to(include(environment: 'beta', subnet: 1, prefix: 'API', ssm_prefix: '/beta/1'))
    end

    it 'returns the stack parameters' do
      ctx = discover_cfn_stack_context(cfn, { instance: 'api', environment: 'beta1' })
      expect(ctx[:parameters].first.parameter_key).to(eq('APIImageId'))
    end

    it 'raises when no stack is found' do
      cfn.stub_responses(:describe_stacks, { stacks: [] })
      expect { discover_cfn_stack_context(cfn, { instance: 'api', environment: 'beta1' }) }
        .to(raise_error(RuntimeError, /Unable to describe stack/))
    end
  end

  describe '#discover_load_balancer' do
    let(:elb) { Aws::ElasticLoadBalancingV2::Client.new(stub_responses: true) }

    context 'when instance is load-balanced' do
      before do
        allow(Aws::ElasticLoadBalancingV2::Client).to(receive(:new).and_return(elb))
        elb.stub_responses(:describe_target_groups, { target_groups: [{ target_group_arn: 'arn:beta1-80', target_group_name: 'beta1-80' }] })
      end

      it 'returns the ELB client and the target group arn', :aggregate_failures do
        client, arn = discover_load_balancer('beta1-StackInstances-x', { instance: 'api' })
        expect(client).to(be(elb))
        expect(arn).to(eq('arn:beta1-80'))
      end
    end

    context 'when instance is not load-balanced' do
      before { allow(Aws::ElasticLoadBalancingV2::Client).to(receive(:new)) }

      it 'returns [nil, nil]' do
        expect(discover_load_balancer('beta1-StackInstances-x', { instance: 'worker' })).to(eq([nil, nil]))
      end

      it 'does not instantiate an ELB client' do
        discover_load_balancer('beta1-StackInstances-x', { instance: 'worker' })
        expect(Aws::ElasticLoadBalancingV2::Client).not_to(have_received(:new))
      end
    end
  end

  describe '#parse_deploy_options' do
    it 'parses mandatory and optional arguments', :aggregate_failures do
      options = parse_deploy_options(%w[--environment beta1 --instance api --profile dev --ami ami-abc])
      expect(options[:environment]).to(eq('beta1'))
      expect(options[:instance]).to(eq('api'))
      expect(options[:profile]).to(eq('dev'))
      expect(options[:ami]).to(eq('ami-abc'))
    end

    it 'prints usage to stderr and exits 1 when a mandatory argument is missing', :aggregate_failures do
      expect do
        expect { parse_deploy_options(%w[--environment beta1 --instance api]) }
          .to(raise_error(SystemExit) { |e| expect(e.status).to(eq(1)) })
      end.to(output(/profile.*Usage:/m).to_stderr)
    end

    %w[-h --help].each do |flag|
      it "exits 0 for #{flag}", :aggregate_failures do
        expect do
          expect { parse_deploy_options([flag]) }
            .to(raise_error(SystemExit) { |e| expect(e.status).to(eq(0)) })
        end.to(output.to_stdout)
      end
    end

    it 'accepts a comma-separated instance list and --sequential_rollout', :aggregate_failures do
      options = parse_deploy_options(%w[--environment beta1 --instance api,grpc --profile dev --sequential_rollout])
      expect(instance_names(options)).to(eq(%w[api grpc]))
      expect(options[:sequential_rollout]).to(be(true))
    end

    it 'rejects --type with more than one instance', :aggregate_failures do
      argv = %w[--environment beta1 --instance api,grpc --profile dev --type t3.large]
      expect do
        expect { parse_deploy_options(argv) }
          .to(raise_error(SystemExit) { |e| expect(e.status).to(eq(1)) })
      end.to(output(/--type cannot be used with more than one instance/).to_stderr)
    end

    it 'rejects an --ami list that does not match the instances', :aggregate_failures do
      argv = %w[--environment beta1 --instance api,grpc --profile dev --ami ami-abc]
      expect do
        expect { parse_deploy_options(argv) }
          .to(raise_error(SystemExit) { |e| expect(e.status).to(eq(1)) })
      end.to(output(/--ami has 1 value\(s\) but --instance has 2/).to_stderr)
    end

    it 'accepts one --ami value per instance' do
      expect(parse_deploy_options(%w[--environment beta1 --instance api,grpc --profile dev --ami ami-abc,none])[:ami]).to(eq('ami-abc,none'))
    end

    it 'rejects an instance list with no names', :aggregate_failures do
      expect do
        expect { parse_deploy_options(%w[--environment beta1 --instance , --profile dev]) }
          .to(raise_error(SystemExit) { |e| expect(e.status).to(eq(1)) })
      end.to(output(/missing argument: instance/).to_stderr)
    end

    it 'derives the help banner from the program basename, not a hardcoded deploy.rb', :aggregate_failures do
      output = help_output_with_program_name('/usr/local/bin/deploy') { parse_deploy_options(%w[--help]) }
      expect(output).to(include('Usage: deploy options'))
      expect(output).not_to(include('deploy.rb'))
    end
  end

  describe '#warm_up_after_scale_up' do
    let(:elb) { Aws::ElasticLoadBalancingV2::Client.new(stub_responses: true) }

    before { allow(self).to(receive_messages(sleep: nil, wait_for_new_instances: nil)) }

    it 'checks the new instances before and after the warm-up' do
      warm_up_after_scale_up(build_rollout(nil, nil, nil, { instance: 'worker' }))
      expect(self).to(have_received(:wait_for_new_instances).twice)
    end

    context 'with grpc instance' do
      before { elb.stub_responses(:describe_target_health, { target_health_descriptions: [{ target: { id: 'i-1' }, target_health: { state: 'healthy' } }] }) }

      it 'waits for healthy targets then sleeps WARMUP only', :aggregate_failures do
        warm_up_after_scale_up(build_rollout(nil, nil, nil, { instance: 'grpc' }, elb: elb, target_group_arn: 'arn:tg'))
        expect(elb.api_requests.map { |request| request[:operation_name] }).to(eq([:describe_target_health]))
        expect(self).to(have_received(:sleep).with(WARMUP).once)
      end
    end

    context 'with worker instance (not load-balanced)' do
      it 'skips ELB checks and sleeps WARMUP' do
        warm_up_after_scale_up(build_rollout(nil, nil, nil, { instance: 'worker' }))
        expect(self).to(have_received(:sleep).with(WARMUP).once)
      end
    end
  end

  describe '#scale_down_after_deploy' do
    let(:asg_client)    { Aws::AutoScaling::Client.new(stub_responses: true)              }
    let(:asg)           { { name: 'beta1-api-asg', desired_capacity: 2, max_size: 4 }     }
    let(:mixed_params)  { { base_capacity: '0', percent_above: '50' }                     }

    before do
      allow(self).to(receive(:sleep))
      allow(asg_client).to(receive(:update_auto_scaling_group).and_call_original)
    end

    context 'when --skip_scale_down' do
      it 'sets max_size and skips scale-down wait', :aggregate_failures do
        scale_down_after_deploy(build_rollout(asg_client, asg, mixed_params, { instance: 'worker', skip_scale_down: true }), 6)
        expect(asg_client).to(have_received(:update_auto_scaling_group).with(hash_including(max_size: 4)))
      end
    end

    context 'with load-balanced instance' do
      before do
        asg_client.stub_responses(:describe_auto_scaling_groups, build_asg_data('beta1-api-asg', instances: [build_asg_instance('i-1'), build_asg_instance('i-2')]))
      end

      it 'restores desired capacity and waits for healthy + count', :aggregate_failures do
        elb = Aws::ElasticLoadBalancingV2::Client.new(stub_responses: true)
        elb.stub_responses(:describe_target_health, { target_health_descriptions: [{ target: { id: 'i-1' }, target_health: { state: 'healthy' } }] })
        scale_down_after_deploy(build_rollout(asg_client, asg, mixed_params, { instance: 'api' }, elb: elb, target_group_arn: 'arn:tg'), 6)
        expect(asg_client).to(have_received(:update_auto_scaling_group).with(hash_including(desired_capacity: 2, max_size: 4)))
      end
    end
  end

  describe '#run_rolling_deploy' do
    let(:asg_client)    { Aws::AutoScaling::Client.new(stub_responses: true)          }
    let(:asg)           { { name: 'beta1-api-asg', desired_capacity: 2, max_size: 4 } }
    let(:mixed_params)  { { base_capacity: '0', percent_above: '50' }                 }

    before do
      allow(self).to(receive(:sleep))
      allow(asg_client).to(receive(:update_auto_scaling_group).and_call_original)
      asg_client.stub_responses(:describe_auto_scaling_groups, build_asg_data('beta1-api-asg', instances: [build_asg_instance('i-1'), build_asg_instance('i-2')]))
    end

    it 'always restores the mixed-instances policy via ensure' do
      captured_params = []
      allow(asg_client).to(receive(:update_auto_scaling_group)) { |params| captured_params << params }
      run_rolling_deploy(build_rollout(asg_client, asg, mixed_params, { instance: 'worker' }), 2)
      expect(captured_params.last.dig(:mixed_instances_policy, :instances_distribution, :on_demand_percentage_above_base_capacity)).to(eq('50'))
    end

    it 'still restores policy when the scale-down wait raises', :aggregate_failures do
      stub_const('MAX_POLL_ATTEMPTS', 1)
      asg_client.stub_responses(:describe_auto_scaling_groups, build_asg_data('beta1-api-asg', instances: %w[i-1 i-2 i-3].map { |id| build_asg_instance(id) }))
      expect { run_rolling_deploy(build_rollout(asg_client, asg, mixed_params, { instance: 'worker' }), 6) }
        .to(raise_error(RuntimeError, /Timed out/))
      expect(asg_client).to(have_received(:update_auto_scaling_group).with(hash_including(mixed_instances_policy: hash_including(instances_distribution: hash_including(on_demand_percentage_above_base_capacity: '50')))).at_least(:once))
    end
  end

  describe '#run_rolling_deploy_with_capacity_rollback' do
    let(:asg_client)    { Aws::AutoScaling::Client.new(stub_responses: true)          }
    let(:asg)           { { name: 'beta1-api-asg', desired_capacity: 2, max_size: 4 } }
    let(:mixed_params)  { { base_capacity: '0', percent_above: '50' }                 }
    let(:plan)          { { new_capacity: 4, new_max: nil }                           }

    before { allow(self).to(receive(:run_rolling_deploy).and_raise(RuntimeError, 'deploy boom')) }

    context 'when the capacity restore succeeds' do
      before { allow(self).to(receive(:update_asg_capacity)) }

      it 'reports the capacity restore on stderr and re-raises' do
        expect { run_rolling_deploy_with_capacity_rollback(build_rollout(asg_client, asg, mixed_params, { instance: 'worker', 'skip-rollback': true }), plan) }
          .to(raise_error(RuntimeError, 'deploy boom').and(output(/Rolling deploy failed, restoring desired capacity to 2/).to_stderr))
      end
    end

    context 'when the job is cancelled' do
      before do
        allow(self).to(receive(:run_rolling_deploy).and_raise(Interrupt))
        allow(self).to(receive(:update_asg_capacity))
      end

      it 'restores the original capacity and re-raises the interrupt', :aggregate_failures do
        expect { run_rolling_deploy_with_capacity_rollback(build_rollout(asg_client, asg, mixed_params, { instance: 'worker' }), plan) }
          .to(raise_error(Interrupt).and(output(/Rolling deploy failed, restoring desired capacity to 2/).to_stderr))
        expect(self).to(have_received(:update_asg_capacity).with(asg_client, 'beta1-api-asg', hash_including(desired_capacity: 2)))
      end
    end

    context 'when the job is terminated' do
      before do
        allow(self).to(receive(:run_rolling_deploy).and_raise(SignalException, 'TERM'))
        allow(self).to(receive(:update_asg_capacity))
      end

      it 'restores the original capacity and re-raises the signal', :aggregate_failures do
        expect { run_rolling_deploy_with_capacity_rollback(build_rollout(asg_client, asg, mixed_params, { instance: 'worker' }), plan) }
          .to(raise_error(SignalException, 'SIGTERM').and(output(/Rolling deploy failed/).to_stderr))
        expect(self).to(have_received(:update_asg_capacity).with(asg_client, 'beta1-api-asg', hash_including(desired_capacity: 2)))
      end
    end

    context 'without --skip-rollback' do
      before { allow(self).to(receive(:update_asg_capacity)) }

      it 're-raises without touching the capacity, which the rollback restores', :aggregate_failures do
        expect { run_rolling_deploy_with_capacity_rollback(build_rollout(asg_client, asg, mixed_params, { instance: 'worker' }), plan) }
          .to(raise_error(RuntimeError, 'deploy boom'))
        expect(self).not_to(have_received(:update_asg_capacity))
      end
    end

    context 'when the capacity restore fails' do
      before { allow(self).to(receive(:update_asg_capacity).and_raise(RuntimeError, 'restore boom')) }

      it 'warns on stderr with the full restore error message and re-raises the deploy error' do
        expect { run_rolling_deploy_with_capacity_rollback(build_rollout(asg_client, asg, mixed_params, { instance: 'worker', 'skip-rollback': true }), plan) }
          .to(raise_error(RuntimeError, 'deploy boom').and(output(/WARNING: failed to restore auto scaling group capacity - beta1-api-asg.*restore boom \(RuntimeError\)/m).to_stderr))
      end

      it 'writes nothing about the failed restore to stdout' do
        expect { run_rolling_deploy_with_capacity_rollback(build_rollout(asg_client, asg, mixed_params, { instance: 'worker', 'skip-rollback': true }), plan) }
          .to(raise_error(RuntimeError, 'deploy boom').and(output('').to_stdout))
      end
    end
  end

  describe '#run_deployment' do
    let(:lambda_client) { Aws::Lambda::Client.new(stub_responses: true)     }
    let(:cloudfront)    { Aws::CloudFront::Client.new(stub_responses: true) }

    before do
      allow($stdin).to(receive(:tty?).and_return(false))
      allow(self).to(receive_messages(check_credentials: 'arn:aws:iam::123456789012:user/deployer', check_permissions: nil, check_for_other_deploys: nil, check_standalones: nil, configure_aws_retries: nil))
      allow(self).to(receive(:with_deploy_lock)) { |_options, &block| block.call }
    end

    context 'with --lambda_publish_version' do
      before do
        allow(Aws::Lambda::Client).to(receive(:new).and_return(lambda_client))
        allow(Aws::CloudFront::Client).to(receive(:new).and_return(cloudfront))
        allow(lambda_client).to(receive(:publish_version).and_call_original)
        lambda_client.stub_responses(:publish_version, { function_arn: 'arn:aws:lambda:us-east-1:123:function:my-function:1' })
        dist_item = build_distribution_item(default_cache_behavior: default_cache_behavior(lambda_function_associations: { quantity: 0, items: [] }))
        cloudfront.stub_responses(:list_distributions, build_distribution_list([dist_item]))
        cloudfront.stub_responses(:get_distribution_config, build_cf_config)
      end

      it 'runs the lambda branch without touching ASG/CFN' do
        run_deployment({ environment: 'beta', instance: 'api', profile: 'dev', lambda_publish_version: 'my-function' })
        expect(lambda_client).to(have_received(:publish_version))
      end

      it 'builds a function_name without spaces so AWS accepts it', :aggregate_failures do
        run_deployment({ environment: 'beta', instance: 'api', profile: 'dev', lambda_publish_version: 'my-function' })
        expect(lambda_client).to(have_received(:publish_version).with(hash_including(function_name: 'beta-my-function')))
        expect(lambda_client).not_to(have_received(:publish_version).with(hash_including(function_name: a_string_matching(/\s/))))
      end
    end

    shared_context 'with a stubbed ASG/CFN deploy path' do
      let(:ctx) do
        { stack_name: 'beta1-StackInstances-x', parameters: [], secret_parameter_keys: %w[DbPassword], environment: 'beta', subnet: 1, prefix: 'API', ssm_prefix: '/beta/1' }
      end
      let(:asg_client) { instance_double(Aws::AutoScaling::Client) }

      before do
        allow(Aws::EC2::Resource).to(receive(:new).and_return(instance_double(Aws::EC2::Resource)))
        allow(Aws::AutoScaling::Resource).to(receive(:new).and_return(instance_double(Aws::AutoScaling::Resource, client: asg_client)))
        allow(Aws::CloudFormation::Client).to(receive(:new).and_return(instance_double(Aws::CloudFormation::Client)))
        allow(self).to(receive(:find_standalone_instance)) { |_ec2, options| ["i-#{options[:instance]}", "#{options[:instance]}-beta1-standalone"] }
        allow(self).to(receive(:create_ami)) { |_ec2, _id, _name, options| "ami-#{options[:instance]}" }
        allow(self).to(receive(:find_auto_scaling_group)) { |_resources, _stack, options| { name: "asg-#{options[:instance]}", min_size: 1, max_size: 4, desired_capacity: 2 } }
        allow(self).to(receive(:capture_ssm_snapshot)) { |deploy| { "/beta/1/#{deploy.prefix}ImageId" => 'ami-old' } }
        allow(self).to(
          receive_messages(
            resolve_capacity_factors: { asg_increase: 1, asg_multiplier: 2 },
            discover_load_balancer: [nil, nil],
            discover_cfn_stack_context: ctx,
            fetch_asg_mixed_parameters: { base_capacity: 0, percent_above: 100 },
            plan_instance_rollout: { new_capacity: 4, new_max: 8 },
            previous_amis: {},
            update_stack_with_ssm_rollback: :updated,
            deploy_config: {},
            record_asg_baseline: nil,
            clear_asg_baseline: nil,
            check_stale_instances: nil,
            resume_scaling: nil,
            suspend_scaling: nil,
            wait_for_asg_instance_count: nil,
            warm_up_after_scale_up: nil
          )
        )
        allow(self).to(receive(:mark_cfn_secrets_for_previous_value!))
        allow(self).to(receive(:update_asg_capacity))
        allow(self).to(receive(:run_rolling_deploy))
        allow(self).to(receive(:update_ssm_parameters_with_rollback))
      end

      def deploy_quietly(options)
        capture_stdout { run_deployment({ environment: 'beta', profile: nil }.merge(options)) }
      end

      def fail_rollout(instance, message)
        allow(self).to(receive(:run_rolling_deploy)) { |rollout, _capacity| raise(message) if instance.nil? || rollout.options[:instance] == instance }
      end

      def fail_rollout_with_rollback(instance, message)
        fail_rollout(instance, message)
        allow(self).to(receive(:roll_back_deploy))
      end
    end

    context 'with the standard ASG/CFN deploy path' do
      include_context 'with a stubbed ASG/CFN deploy path'

      it 'routes the SSM parameter update through the rollback-protected path with the snapshot' do
        deploy_quietly(instance: 'api')
        expect(self).to(have_received(:update_ssm_parameters_with_rollback).with([have_attributes(ami_id: 'ami-api', parameters: [], prefix: 'API', ssm_prefix: '/beta/1')], instance_map('/beta/1/APIImageId': 'ami-old')))
      end

      it 'looks up the ASG and target group from the discovered stack', :aggregate_failures do
        deploy_quietly(instance: 'api')
        expect(self).to(have_received(:find_auto_scaling_group).with(anything, 'beta1-StackInstances-x', anything))
        expect(self).to(have_received(:discover_load_balancer).with('beta1-StackInstances-x', anything))
      end

      it 'passes the template-discovered NoEcho keys to the secret marker' do
        deploy_quietly(instance: 'api')
        expect(self).to(have_received(:mark_cfn_secrets_for_previous_value!).with([], %w[DbPassword]))
      end

      it 'uses the supplied --ami without creating an image', :aggregate_failures do
        deploy_quietly(instance: 'api', ami: 'ami-supplied')
        expect(self).not_to(have_received(:create_ami))
        expect(self).to(have_received(:update_ssm_parameters_with_rollback).with([have_attributes(ami_id: 'ami-supplied')], anything))
      end

      it 'logs single-instance runs without an instance tag' do
        expect(deploy_quietly(instance: 'api')).not_to(include('[api]'))
      end

      it 'rolls a failed rollout back and reports it' do
        fail_rollout(nil, 'deploy blew up')
        allow(self).to(receive(:roll_back_deploy))
        expect { deploy_quietly(instance: 'api') }
          .to(raise_error(DeployErrors::RolledBack, /rolled back to the previous AMIs: deploy blew up/).and(output.to_stderr))
      end

      it 'rolls back with the SSM snapshot and the mixed-instances policy', :aggregate_failures do
        fail_rollout(nil, 'deploy blew up')
        allow(self).to(receive(:roll_back_deploy))
        expect { deploy_quietly(instance: 'api') }
          .to(raise_error(DeployErrors::RolledBack).and(output.to_stderr))
        expect(self).to(have_received(:roll_back_deploy).with(anything, anything, instance_map('/beta/1/APIImageId': 'ami-old'), { base_capacity: 0, percent_above: 100 }))
      end

      it 'needs a human when the rollback fails too' do
        fail_rollout(nil, 'deploy blew up')
        allow(self).to(receive(:roll_back_deploy).and_raise('stack update failed'))
        expect { deploy_quietly(instance: 'api') }
          .to(raise_error(DeployErrors::NeedsHuman, /deploy blew up.*stack update failed/).and(output(/resume-processes.*asg-api/).to_stderr))
      end

      it 'restores the original desired capacity with --skip-rollback and needs a human', :aggregate_failures do
        fail_rollout_with_rollback(nil, 'deploy blew up')
        expect { deploy_quietly(instance: 'api', 'skip-rollback': true) }
          .to(raise_error(DeployErrors::NeedsHuman, /deploy blew up \(--skip-rollback/).and(output.to_stderr))
        expect(self).to(have_received(:update_asg_capacity).with(asg_client, 'asg-api', hash_including(desired_capacity: 2, max_size: 4)))
        expect(self).not_to(have_received(:roll_back_deploy))
      end

      it 'reports the deploy failure, not the restore failure, when the restore also fails' do
        fail_rollout(nil, 'deploy blew up')
        allow(self).to(receive(:update_asg_capacity)) { |_client, _name, **kwargs| raise(StandardError, 'restore failed') if kwargs[:desired_capacity] == 2 }
        expect { deploy_quietly(instance: 'api', 'skip-rollback': true) }
          .to(raise_error(DeployErrors::NeedsHuman, /deploy blew up/).and(output.to_stderr))
      end

      it 'still checks the rollouts when the stack has no updates' do
        allow(self).to(receive(:update_stack_with_ssm_rollback).and_return(:no_updates))
        deploy_quietly(instance: 'api,grpc')
        expect(self).to(have_received(:plan_instance_rollout).twice)
      end
    end

    context 'with several instances' do
      include_context 'with a stubbed ASG/CFN deploy path'

      let(:all_deploys) { [have_attributes(prefix: 'API', ami_id: 'ami-api'), have_attributes(prefix: 'GRPC', ami_id: 'ami-grpc'), have_attributes(prefix: 'Worker', ami_id: 'ami-worker')] }

      it 'tags log lines with the instance name', :aggregate_failures do
        output = deploy_quietly(instance: 'api,grpc')
        expect(output).to(include('[api] Increasing desired capacity'))
        expect(output).to(include('[grpc] Increasing desired capacity'))
      end

      it 'discovers every target before creating any AMI', :aggregate_failures do
        allow(self).to(receive(:find_auto_scaling_group)) { |_resources, _stack, options| options[:instance] == 'grpc' ? raise('Unable to find auto scaling group') : { name: 'asg-api' } }
        expect { deploy_quietly(instance: 'api,grpc') }
          .to(raise_error(RuntimeError, 'Unable to find auto scaling group'))
        expect(self).not_to(have_received(:create_ami))
      end

      it 'updates SSM once for every instance' do
        deploy_quietly(instance: 'api,grpc,worker')
        expect(self).to(have_received(:update_ssm_parameters_with_rollback).once.with(all_deploys, hash_including('/beta/1/APIImageId', '/beta/1/GRPCImageId', '/beta/1/WorkerImageId')))
      end

      it 'updates the stack and its secrets once for every instance', :aggregate_failures do
        deploy_quietly(instance: 'api,grpc,worker')
        expect(self).to(have_received(:update_stack_with_ssm_rollback).once.with(anything, all_deploys, anything))
        expect(self).to(have_received(:mark_cfn_secrets_for_previous_value!).once)
      end

      it 'rolls out every ASG' do
        deploy_quietly(instance: 'api,grpc')
        expect(self).to(have_received(:update_asg_capacity).with(asg_client, 'asg-grpc', hash_including(desired_capacity: 4)))
      end

      it 'does not touch SSM or the stack when an AMI fails', :aggregate_failures do
        allow(self).to(receive(:create_ami)) { |_ec2, _id, _name, options| options[:instance] == 'grpc' ? raise('snapshot failed') : 'ami-api' }
        expect { deploy_quietly(instance: 'api,grpc') }
          .to(raise_error(RuntimeError, 'AMI creation failed for: grpc').and(output.to_stderr))
        expect(self).not_to(have_received(:update_stack_with_ssm_rollback))
      end

      it 'finishes the other rollouts when one fails, then rolls them all back', :aggregate_failures do
        fail_rollout_with_rollback('grpc', 'grpc unhealthy')
        expect { deploy_quietly(instance: 'api,grpc') }
          .to(raise_error(DeployErrors::RolledBack, /Deployment failed for: grpc/).and(output(/Deployment for grpc: FAILED - grpc unhealthy/).to_stderr))
        expect(self).to(have_received(:run_rolling_deploy).twice)
        expect(self).to(have_received(:roll_back_deploy).with(anything, hash_including('api', 'grpc'), anything, anything))
      end

      it 'restores the capacity of the ASG whose rollout failed with --skip-rollback', :aggregate_failures do
        fail_rollout('grpc', 'grpc unhealthy')
        expect { deploy_quietly(instance: 'api,grpc', 'skip-rollback': true) }
          .to(raise_error(DeployErrors::NeedsHuman).and(output.to_stderr))
        expect(self).to(have_received(:update_asg_capacity).with(asg_client, 'asg-grpc', hash_including(desired_capacity: 2, max_size: 4)))
      end
    end

    context 'with concurrent rollouts' do
      include_context 'with a stubbed ASG/CFN deploy path'

      let(:started) { Queue.new }

      before do
        allow(self).to(receive(:run_rolling_deploy)) do
          started << 1
          Timeout.timeout(2) { sleep(0.01) until started.size == 2 }
        end
      end

      it 'runs the rollouts at the same time by default' do
        expect { deploy_quietly(instance: 'api,grpc') }
          .not_to(raise_error)
      end
    end

    context 'with --sequential_rollout' do
      include_context 'with a stubbed ASG/CFN deploy path'

      let(:order) { [] }

      before do
        allow(self).to(receive(:run_rolling_deploy)) do |rollout, _capacity|
          order << "start-#{rollout.options[:instance]}"
          sleep(0.02)
          order << "end-#{rollout.options[:instance]}"
        end
      end

      it 'runs the rollouts one at a time' do
        deploy_quietly(instance: 'api,grpc', sequential_rollout: true)
        expect(order).to(eq(%w[start-api end-api start-grpc end-grpc]))
      end
    end

    context 'with --create_ami_only' do
      before do
        allow(Aws::EC2::Resource).to(receive(:new).and_return(instance_double(Aws::EC2::Resource)))
        allow(self).to(receive(:find_standalone_instance)) { |_ec2, options| ["i-#{options[:instance]}", "#{options[:instance]}-beta1-standalone"] }
        allow(self).to(receive(:create_ami)) { |_ec2, _id, _name, options| "ami-#{options[:instance]}" }
        allow(self).to(receive(:discover_deploy_targets).and_raise(StandardError.new('reached the deploy path')))
        allow(self).to(receive(:deploy_to_targets).and_raise(StandardError.new('reached the deploy path')))
      end

      it 'returns after creating the AMI without starting a deployment', :aggregate_failures do
        expect { run_deployment({ environment: 'beta', instance: 'api', profile: nil, create_ami_only: true }) }
          .to(output(/--create_ami_only was supplied/).to_stdout)
        expect(self).not_to(have_received(:discover_deploy_targets))
      end

      it 'creates an AMI for every instance and stops' do
        capture_stdout { run_deployment({ environment: 'beta', instance: 'api,grpc', profile: nil, create_ami_only: true }) }
        expect(self).to(have_received(:create_ami).twice)
      end

      it 'continues the deployment when --ami was supplied alongside it' do
        expect { run_deployment({ environment: 'beta', instance: 'api', profile: nil, create_ami_only: true, ami: 'ami-supplied' }) }
          .to(raise_error(StandardError, 'reached the deploy path'))
      end
    end
  end

  describe '#update_stack_with_ssm_rollback' do
    let(:cfn)          { Aws::CloudFormation::Client.new(stub_responses: true) }
    let(:ssm)          { Aws::SSM::Client.new(stub_responses: true)            }
    let(:param_name)   { '/beta/1/APIImageId'                                  }
    let(:ssm_snapshot) { { param_name => 'ami-old' }                           }

    before do
      allow(Aws::SSM::Client).to(receive(:new).and_return(ssm))
      allow(ssm).to(receive(:put_parameter).and_call_original)
    end

    context 'when CloudFormation update succeeds' do
      before do
        allow(cfn).to(receive(:update_stack).and_call_original)
        allow(self).to(receive(:sleep))
        cfn.stub_responses(:describe_stacks, { stacks: [{ stack_name: 'test-stack', stack_status: 'UPDATE_COMPLETE', creation_time: Time.now }] })
      end

      it 'does not restore SSM parameters' do
        update_stack_with_ssm_rollback(cfn, [build_deploy_context], ssm_snapshot)
        expect(ssm).not_to(have_received(:put_parameter))
      end
    end

    context 'when CloudFormation update fails with a generic error' do
      before { allow(cfn).to(receive(:update_stack).and_raise(StandardError.new('boom'))) }

      it 'restores SSM parameters and re-raises', :aggregate_failures do
        expect { update_stack_with_ssm_rollback(cfn, [build_deploy_context], ssm_snapshot) }
          .to(raise_error(StandardError, 'boom'))
        expect(ssm).to(have_received(:put_parameter).with(hash_including(name: param_name, value: 'ami-old')))
      end

      it 'reports the rollback on stderr' do
        expect { update_stack_with_ssm_rollback(cfn, [build_deploy_context], ssm_snapshot) }
          .to(raise_error(StandardError, 'boom').and(output(/CloudFormation update failed, rolling back SSM parameters/).to_stderr))
      end
    end

    context 'when CloudFormation returns "No updates are to be performed"' do
      before { allow(cfn).to(receive(:update_stack).and_raise(Aws::CloudFormation::Errors::ValidationError.new(nil, 'No updates are to be performed'))) }

      it 'returns :no_updates without restoring SSM parameters', :aggregate_failures do
        result = nil
        expect { result = update_stack_with_ssm_rollback(cfn, [build_deploy_context], ssm_snapshot) }
          .to(output.to_stderr)
        expect(result).to(eq(:no_updates))
        expect(ssm).not_to(have_received(:put_parameter))
      end
    end

    context 'when CloudFormation returns a genuine ValidationError' do
      before { allow(cfn).to(receive(:update_stack).and_raise(Aws::CloudFormation::Errors::ValidationError.new(nil, 'Template validation failed'))) }

      it 'restores SSM parameters and re-raises', :aggregate_failures do
        expect { update_stack_with_ssm_rollback(cfn, [build_deploy_context], ssm_snapshot) }
          .to(raise_error(Aws::CloudFormation::Errors::ValidationError).and(output(/CloudFormation update failed, rolling back SSM parameters/).to_stderr))
        expect(ssm).to(have_received(:put_parameter).with(hash_including(name: param_name, value: 'ami-old')))
      end
    end

    context 'when the job is cancelled during the stack update' do
      before { allow(cfn).to(receive(:update_stack).and_raise(Interrupt)) }

      it 'restores SSM parameters and re-raises the interrupt', :aggregate_failures do
        expect { update_stack_with_ssm_rollback(cfn, [build_deploy_context], ssm_snapshot) }
          .to(raise_error(Interrupt).and(output(/CloudFormation update failed, rolling back SSM parameters/).to_stderr))
        expect(ssm).to(have_received(:put_parameter).with(hash_including(name: param_name, value: 'ami-old')))
      end
    end

    context 'with empty snapshot' do
      before { allow(cfn).to(receive(:update_stack).and_raise(StandardError.new('boom'))) }

      it 'still re-raises but does not call put_parameter', :aggregate_failures do
        expect { update_stack_with_ssm_rollback(cfn, [build_deploy_context], {}) }
          .to(raise_error(StandardError, 'boom'))
        expect(ssm).not_to(have_received(:put_parameter))
      end
    end
  end

  describe '#update_ssm_parameters_with_rollback' do
    let(:ssm)          { Aws::SSM::Client.new(stub_responses: true) }
    let(:param_name)   { '/beta/1/APIImageId'                                                                }
    let(:ssm_snapshot) { { param_name => 'ami-old' }                                                         }
    let(:parameter)    { instance_double(Aws::CloudFormation::Types::Parameter, parameter_key: 'APIImageId') }
    let(:asg)          { { min_size: 1, max_size: 4, desired_capacity: 2 }                                   }

    # asg/options are irrelevant for the APIImageId path (resolve_parameter_value returns ami_id),
    # so options is passed inline rather than memoized to keep the helper count within RuboCop limits.
    before { allow(Aws::SSM::Client).to(receive(:new).and_return(ssm)) }

    context 'when the parameter writes succeed' do
      before { allow(ssm).to(receive(:put_parameter).and_call_original) }

      it 'writes the new values and does NOT restore the snapshot', :aggregate_failures do
        update_ssm_parameters_with_rollback([build_deploy_context(parameters: [parameter], ami_id: 'ami-new', asg: asg)], ssm_snapshot)
        expect(ssm).to(have_received(:put_parameter).with(hash_including(name: param_name, value: 'ami-new')))
        expect(ssm).not_to(have_received(:put_parameter).with(hash_including(value: 'ami-old')))
      end
    end

    context 'when put_parameter fails mid-loop' do
      # Fail the new-value write (the update), but let the snapshot restore succeed.
      before do
        allow(ssm).to(receive(:put_parameter)) do |args|
          raise(Aws::SSM::Errors::ThrottlingException.new(nil, 'throttled')) if args[:value] == 'ami-new'
        end
      end

      it 'restores the snapshot and re-raises', :aggregate_failures do
        expect { update_ssm_parameters_with_rollback([build_deploy_context(parameters: [parameter], ami_id: 'ami-new', asg: asg)], ssm_snapshot) }
          .to(raise_error(Aws::SSM::Errors::ThrottlingException))
        expect(ssm).to(have_received(:put_parameter).with(hash_including(name: param_name, value: 'ami-old')))
      end

      it 'reports the rollback on stderr' do
        expect { update_ssm_parameters_with_rollback([build_deploy_context(parameters: [parameter], ami_id: 'ami-new', asg: asg)], ssm_snapshot) }
          .to(raise_error(Aws::SSM::Errors::ThrottlingException).and(output(/SSM parameter update failed, rolling back SSM parameters/).to_stderr))
      end
    end

    context 'when the job is terminated mid-loop' do
      before do
        allow(ssm).to(receive(:put_parameter)) do |args|
          raise(SignalException, 'TERM') if args[:value] == 'ami-new'
        end
      end

      it 'restores the snapshot and re-raises the signal', :aggregate_failures do
        expect { update_ssm_parameters_with_rollback([build_deploy_context(parameters: [parameter], ami_id: 'ami-new', asg: asg)], ssm_snapshot) }
          .to(raise_error(SignalException).and(output(/SSM parameter update failed, rolling back SSM parameters/).to_stderr))
        expect(ssm).to(have_received(:put_parameter).with(hash_including(name: param_name, value: 'ami-old')))
      end
    end

    context 'with several instances' do
      before { allow(ssm).to(receive(:put_parameter).and_call_original) }

      it 'writes the new values of every instance' do
        grpc_parameter = instance_double(Aws::CloudFormation::Types::Parameter, parameter_key: 'GRPCImageId')
        api = build_deploy_context(parameters: [parameter, grpc_parameter], ami_id: 'ami-api', asg: asg)
        grpc = DeployContext.new(options: {}, asg: asg, ami_id: 'ami-grpc', stack: { stack_name: 'test-stack', parameters: [parameter, grpc_parameter], prefix: 'GRPC', ssm_prefix: '/beta/1' })
        update_ssm_parameters_with_rollback([api, grpc], ssm_snapshot)
        expect(ssm).to(have_received(:put_parameter).with(hash_including(name: '/beta/1/GRPCImageId', value: 'ami-grpc')))
      end
    end

    context 'with an empty snapshot' do
      before do
        allow(ssm).to(receive(:put_parameter)) do |args|
          raise(Aws::SSM::Errors::ThrottlingException.new(nil, 'throttled')) if args[:value] == 'ami-new'
        end
      end

      it 're-raises but performs no restore writes', :aggregate_failures do
        expect { update_ssm_parameters_with_rollback([build_deploy_context(parameters: [parameter], ami_id: 'ami-new', asg: asg)], {}) }
          .to(raise_error(Aws::SSM::Errors::ThrottlingException))
        expect(ssm).not_to(have_received(:put_parameter).with(hash_including(value: 'ami-old')))
      end
    end
  end

  describe '#capture_ssm_snapshot' do
    let(:ssm)        { Aws::SSM::Client.new(stub_responses: true)        }
    let(:asg)        { { min_size: 1, max_size: 4, desired_capacity: 2 } }
    let(:options)    { { type: 't3.micro' }                              }
    let(:param_name) { '/beta/1/APIImageId'                              }

    before { allow(Aws::SSM::Client).to(receive(:new).and_return(ssm)) }

    context 'when SSM parameters exist' do
      before { ssm.stub_responses(:get_parameters, { parameters: [{ name: param_name, value: 'ami-old' }] }) }

      it 'returns a hash of parameter names to values' do
        parameter = instance_double(Aws::CloudFormation::Types::Parameter, parameter_key: 'APIImageId')
        result = capture_ssm_snapshot(build_deploy_context(parameters: [parameter], ami_id: 'ami-new', asg: asg, options: options))
        expect(result).to(eq(param_name => 'ami-old'))
      end
    end

    context 'when no parameters need updating' do
      it 'returns empty hash' do
        parameter = instance_double(Aws::CloudFormation::Types::Parameter, parameter_key: 'Unknown')
        expect(capture_ssm_snapshot(build_deploy_context(parameters: [parameter], ami_id: 'ami-new', asg: asg, options: options))).to(eq({}))
      end
    end
  end

  describe '#restore_ssm_parameters' do
    let(:ssm)        { Aws::SSM::Client.new(stub_responses: true) }
    let(:param_name) { '/beta/1/APIImageId'                       }

    before do
      allow(Aws::SSM::Client).to(receive(:new).and_return(ssm))
      allow(ssm).to(receive(:put_parameter).and_call_original)
    end

    it 'restores each parameter to its previous value' do
      restore_ssm_parameters(param_name => 'ami-old')
      expect(ssm).to(have_received(:put_parameter).with(hash_including(name: param_name, value: 'ami-old')))
    end

    it 'does nothing when snapshot is empty' do
      restore_ssm_parameters({})
      expect(ssm).not_to(have_received(:put_parameter))
    end
  end

  describe '#fetch_asg_mixed_parameters' do
    let(:ssm) { Aws::SSM::Client.new(stub_responses: true) }

    before { allow(Aws::SSM::Client).to(receive(:new).and_return(ssm)) }

    context 'when both parameters exist' do
      before { ssm.stub_responses(:get_parameters, { parameters: [{ name: '/beta/1/OnDemandPercentAbove', value: '100' }, { name: '/beta/1/OnDemandBaseCapacity', value: '2' }] }) }

      it 'returns percent_above and base_capacity', :aggregate_failures do
        result = fetch_asg_mixed_parameters('beta', 1)
        expect(result[:percent_above]).to(eq('100'))
        expect(result[:base_capacity]).to(eq('2'))
      end
    end

    context 'when both parameters exist for DR environment' do
      before { ssm.stub_responses(:get_parameters, { parameters: [{ name: '/beta/3/OnDemandPercentAbove', value: '50' }, { name: '/beta/3/OnDemandBaseCapacity', value: '1' }] }) }

      it 'returns percent_above and base_capacity for DR subnet', :aggregate_failures do
        result = fetch_asg_mixed_parameters('beta', 3)
        expect(result[:percent_above]).to(eq('50'))
        expect(result[:base_capacity]).to(eq('1'))
      end
    end

    context 'when OnDemandPercentAbove is missing' do
      before { ssm.stub_responses(:get_parameters, { parameters: [{ name: '/beta/1/OnDemandBaseCapacity', value: '2' }] }) }

      it 'raises an error' do
        expect { fetch_asg_mixed_parameters('beta', 1) }
          .to(raise_error(RuntimeError, /OnDemandPercentAbove/))
      end
    end

    context 'when OnDemandBaseCapacity is missing' do
      before { ssm.stub_responses(:get_parameters, { parameters: [{ name: '/beta/1/OnDemandPercentAbove', value: '100' }] }) }

      it 'raises an error' do
        expect { fetch_asg_mixed_parameters('beta', 1) }
          .to(raise_error(RuntimeError, /OnDemandBaseCapacity/))
      end
    end
  end

  describe '#update_asg_capacity' do
    let(:asg_client) { Aws::AutoScaling::Client.new(stub_responses: true) }

    before { allow(asg_client).to(receive(:update_auto_scaling_group).and_call_original) }

    it 'updates ASG with base_capacity and percent_above' do
      update_asg_capacity(asg_client, 'test-asg', base_capacity: '2', percent_above: '100')
      expect(asg_client).to(have_received(:update_auto_scaling_group).with(hash_including(auto_scaling_group_name: 'test-asg')))
    end

    it 'includes desired_capacity when provided' do
      update_asg_capacity(asg_client, 'test-asg', base_capacity: '2', percent_above: '100', desired_capacity: 4)
      expect(asg_client).to(have_received(:update_auto_scaling_group).with(hash_including(desired_capacity: 4)))
    end

    it 'includes max_size when provided' do
      update_asg_capacity(asg_client, 'test-asg', base_capacity: '2', percent_above: '100', max_size: 8)
      expect(asg_client).to(have_received(:update_auto_scaling_group).with(hash_including(max_size: 8)))
    end

    it 'excludes desired_capacity and max_size when nil', :aggregate_failures do
      update_asg_capacity(asg_client, 'test-asg', base_capacity: '2', percent_above: '100')
      expect(asg_client).to(have_received(:update_auto_scaling_group)) do |params|
        expect(params).not_to(have_key(:desired_capacity))
        expect(params).not_to(have_key(:max_size))
      end
    end
  end

  describe '#publish_lambda_and_update_cloudfront' do
    let(:lambda_client) { Aws::Lambda::Client.new(stub_responses: true)     }
    let(:cloudfront)    { Aws::CloudFront::Client.new(stub_responses: true) }

    before do
      allow(Aws::Lambda::Client).to(receive(:new).and_return(lambda_client))
      allow(Aws::CloudFront::Client).to(receive(:new).and_return(cloudfront))
      allow(lambda_client).to(receive(:publish_version).and_call_original)
      allow(cloudfront).to(receive(:update_distribution).and_call_original)
      lambda_client.stub_responses(:publish_version, { function_arn: 'arn:aws:lambda:us-east-1:123:function:my-function:1' })
    end

    context 'when distribution matches' do
      before do
        dist_item = build_distribution_item(
          default_cache_behavior: default_cache_behavior(lambda_function_associations: { quantity: 0, items: [] })
        )
        cloudfront.stub_responses(:list_distributions, build_distribution_list([dist_item]))
        cloudfront.stub_responses(:get_distribution_config, build_cf_config)
      end

      it 'publishes lambda version and updates distribution', :aggregate_failures do
        publish_lambda_and_update_cloudfront({ environment: 'beta', lambda_publish_version: 'my-function' })
        expect(lambda_client).to(have_received(:publish_version))
        expect(cloudfront).to(have_received(:update_distribution))
      end
    end

    context 'when no distribution matches' do
      before { cloudfront.stub_responses(:list_distributions, build_distribution_list([])) }

      it 'raises an error' do
        expect { publish_lambda_and_update_cloudfront({ environment: 'beta', lambda_publish_version: 'my-function' }) }
          .to(raise_error(RuntimeError, 'Unable to find cloudfront distribution'))
      end
    end
  end

  describe '#update_distribution_lambda' do
    let(:cloudfront) { Aws::CloudFront::Client.new(stub_responses: true) }
    let(:function_arn) { 'arn:aws:lambda:us-east-1:123:function:test:1' }

    before do
      allow(cloudfront).to(receive(:get_distribution_config).and_call_original)
      allow(cloudfront).to(receive(:update_distribution).and_call_original)
    end

    context 'when ARN already matches' do
      it 'skips update' do
        distribution = build_distribution_double('DIST123', nil, 1, [build_lambda_item(function_arn)])
        update_distribution_lambda(cloudfront, distribution, function_arn)
        expect(cloudfront).not_to(have_received(:get_distribution_config))
      end
    end

    context 'when existing association has different ARN' do
      before do
        assoc = { quantity: 1, items: [{ event_type: 'viewer-request', include_body: false, lambda_function_arn: 'arn:aws:lambda:old:1' }] }
        cloudfront.stub_responses(:get_distribution_config, build_cf_config(assoc))
      end

      it 'updates with new ARN' do
        distribution = build_distribution_double('DIST123', nil, 1, [build_lambda_item('arn:aws:lambda:us-east-1:123:function:old:1')])
        update_distribution_lambda(cloudfront, distribution, function_arn)
        expect(cloudfront).to(have_received(:update_distribution))
      end
    end

    context 'when no existing association' do
      before { cloudfront.stub_responses(:get_distribution_config, build_cf_config) }

      it 'adds new association' do
        distribution = build_distribution_double('DIST123', nil, 0, [])
        update_distribution_lambda(cloudfront, distribution, function_arn)
        expect(cloudfront).to(have_received(:update_distribution))
      end
    end

    context 'when viewer-request ARN matches but is not the first association' do
      it 'skips update' do
        items = [build_lambda_item('arn:aws:lambda:origin:1', 'origin-request'), build_lambda_item(function_arn)]
        distribution = build_distribution_double('DIST123', nil, 2, items)
        update_distribution_lambda(cloudfront, distribution, function_arn)
        expect(cloudfront).not_to(have_received(:get_distribution_config))
      end
    end

    context 'when a non viewer-request association already has the ARN' do
      before do
        origin = { event_type: 'origin-request', include_body: false, lambda_function_arn: function_arn }
        viewer = { event_type: 'viewer-request', include_body: false, lambda_function_arn: 'arn:aws:lambda:old:1' }
        cloudfront.stub_responses(:get_distribution_config, build_cf_config({ quantity: 2, items: [origin, viewer] }))
      end

      it 'still updates the viewer-request association' do
        items = [build_lambda_item(function_arn, 'origin-request'), build_lambda_item('arn:aws:lambda:old:1')]
        distribution = build_distribution_double('DIST123', nil, 2, items)
        update_distribution_lambda(cloudfront, distribution, function_arn)
        expect(cloudfront).to(have_received(:update_distribution))
      end
    end

    context 'when multiple associations exist' do
      let(:origin_arn) { 'arn:aws:lambda:us-east-1:123:function:origin:1' }
      let(:sent_associations) do
        associations = nil
        allow(cloudfront).to(receive(:update_distribution)) { |params| associations = params[:distribution_config].default_cache_behavior.lambda_function_associations }
        update_distribution_lambda(cloudfront, build_distribution_double('DIST123', nil, 2, []), function_arn)
        associations
      end

      before do
        origin = { event_type: 'origin-request', include_body: false, lambda_function_arn: origin_arn }
        viewer = { event_type: 'viewer-request', include_body: false, lambda_function_arn: 'arn:aws:lambda:old:1' }
        cloudfront.stub_responses(:get_distribution_config, build_cf_config({ quantity: 2, items: [origin, viewer] }))
      end

      it 'updates only the viewer-request association', :aggregate_failures do
        pairs = sent_associations.items.map { |item| [item[:event_type], item[:lambda_function_arn]] }
        expect(pairs).to(eq([['origin-request', origin_arn], ['viewer-request', function_arn]]))
        expect(sent_associations.quantity).to(eq(2))
      end
    end

    context 'when associations exist without a viewer-request entry' do
      let(:origin_arn) { 'arn:aws:lambda:us-east-1:123:function:origin:1' }
      let(:sent_associations) do
        associations = nil
        allow(cloudfront).to(receive(:update_distribution)) { |params| associations = params[:distribution_config].default_cache_behavior.lambda_function_associations }
        update_distribution_lambda(cloudfront, build_distribution_double('DIST123', nil, 1, [build_lambda_item(origin_arn, 'origin-request')]), function_arn)
        associations
      end

      before do
        origin = { event_type: 'origin-request', include_body: false, lambda_function_arn: origin_arn }
        cloudfront.stub_responses(:get_distribution_config, build_cf_config({ quantity: 1, items: [origin] }))
      end

      it 'adds a viewer-request association and keeps the existing one', :aggregate_failures do
        pairs = sent_associations.items.map { |item| [item[:event_type], item[:lambda_function_arn]] }
        expect(pairs).to(eq([['origin-request', origin_arn], ['viewer-request', function_arn]]))
        expect(sent_associations.quantity).to(eq(2))
      end
    end
  end
end
