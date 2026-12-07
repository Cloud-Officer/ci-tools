# frozen_string_literal: true

module Deploy
  module Ssm
    SSM_POLL_INTERVAL = 2
    SSM_MAX_POLL_ATTEMPTS = 60
    SSM_PENDING_STATUSES = %w[Pending InProgress Delayed].freeze
    SSM_RESTORE_TIMEOUT = 300
    RESET_PARAMETERS = %w[InstanceEnabled WorkerInstanceEnabled].freeze
    REQUIRED_RESET_PARAMETERS = %w[InstanceEnabled].freeze
    LOCK_PARAMETER_PREFIX = '/deploy-rb/locks'

    public_constant :SSM_POLL_INTERVAL, :SSM_MAX_POLL_ATTEMPTS, :SSM_PENDING_STATUSES, :SSM_RESTORE_TIMEOUT, :RESET_PARAMETERS, :REQUIRED_RESET_PARAMETERS, :LOCK_PARAMETER_PREFIX

    module Parameters
      private

      def update_ssm_parameters(deploy)
        ssm = Aws::SSM::Client.new
        deploy.parameters.each do |parameter|
          replace_with = resolve_parameter_value(parameter.parameter_key, deploy)
          next if replace_with.nil?

          log("Updating SSM parameter '#{deploy.ssm_prefix}/#{parameter.parameter_key}' with value = '#{replace_with}'...")
          with_network_retries("updating #{parameter.parameter_key}") { ssm.put_parameter({ name: "#{deploy.ssm_prefix}/#{parameter.parameter_key}", value: replace_with, type: 'String', overwrite: true }) }
        end
      end

      def capture_ssm_snapshot(deploy)
        names =
          deploy.parameters.filter_map do |parameter|
            next if resolve_parameter_value(parameter.parameter_key, deploy).nil?

            "#{deploy.ssm_prefix}/#{parameter.parameter_key}"
          end

        return {} if names.empty?

        ssm = Aws::SSM::Client.new
        response = with_network_retries('reading the current SSM values') { ssm.get_parameters({ names: names, with_decryption: true }) }
        response.parameters.to_h { |p| [p.name, p.value] }
      end

      def aws_profile_arguments
        Aws.config[:profile] ? ['--profile', Aws.config[:profile]] : []
      end

      def print_ssm_restore_commands(ssm_snapshot)
        profile = aws_profile_arguments
        ssm_snapshot.each { |name, value| log_warn("  #{Shellwords.join(['aws', 'ssm', 'put-parameter', *profile, '--overwrite', '--type', 'String', '--name', name, '--value', value])}") }
      end

      def restore_ssm_parameters!(ssm_snapshot)
        return if ssm_snapshot.empty?

        ssm = Aws::SSM::Client.new
        deadline = Time.now + SSM_RESTORE_TIMEOUT

        ssm_snapshot.each do |name, value|
          log("Restoring SSM parameter '#{name}' to '#{value}'...")
          with_network_retries("restoring #{name}", deadline: deadline) { ssm.put_parameter({ name: name, value: value, type: 'String', overwrite: true }) }
        end
      end

      def restore_ssm_parameters(ssm_snapshot)
        restore_ssm_parameters!(ssm_snapshot)
      rescue StandardError => e
        log_warn("Could not restore the SSM parameters (#{e.message}). Restore them by hand:")
        print_ssm_restore_commands(ssm_snapshot)
      end

      def update_ssm_parameters_with_rollback(deploys, ssm_snapshot)
        deploys.each { |deploy| update_ssm_parameters(deploy) }
      rescue StandardError, SignalException
        log_warn('SSM parameter update failed, rolling back SSM parameters...')
        restore_ssm_parameters(ssm_snapshot)
        raise
      end

      def report_unknown_stack_outcome(stack_name, ssm_snapshot)
        log_warn("The update of #{stack_name} may still be running in AWS, so the SSM parameters keep their new values.")
        return if ssm_snapshot.empty?

        log_warn('If it fails or rolls back, restore them:')
        print_ssm_restore_commands(ssm_snapshot)
      end

      def with_stack_ssm_rollback(stack_name, ssm_snapshot)
        yield
      rescue StandardError, SignalException => e
        if transient_error?(e)
          report_unknown_stack_outcome(stack_name, ssm_snapshot)
        else
          log_warn('CloudFormation update failed, rolling back SSM parameters...')
          restore_ssm_parameters(ssm_snapshot)
        end

        raise
      end

      def update_stack_with_ssm_rollback(cfn, deploys, ssm_snapshot)
        with_stack_ssm_rollback(deploys.first.stack_name, ssm_snapshot) { update_cloudformation_stack(cfn, deploys) }
      end

      def planned_ssm_values(deploys)
        deploys.each_with_object({}) do |deploy, planned|
          deploy.parameters.each do |parameter|
            value = resolve_parameter_value(parameter.parameter_key, deploy)
            planned["#{deploy.ssm_prefix}/#{parameter.parameter_key}"] = value unless value.nil?
          end
        end
      end
    end

    module Lock
      private

      def deploy_lock_name(options)
        "#{LOCK_PARAMETER_PREFIX}/#{options[:profile]}/#{options[:environment]}".gsub(%r{[^\w./-]}, '_')
      end

      def deploy_lock_holder(ssm, name)
        ssm.get_parameter({ name: name }).parameter.value
      rescue Aws::SSM::Errors::ServiceError
        'unknown'
      end

      def acquire_deploy_lock(ssm, name, owner)
        with_network_retries("taking the deploy lock #{name}") { ssm.put_parameter({ name: name, value: owner, type: 'String', overwrite: false }) }
      rescue Aws::SSM::Errors::ParameterAlreadyExists
        holder = deploy_lock_holder(ssm, name)
        return if holder == owner

        raise(PreflightError, "Another deploy is already running for #{name.delete_prefix("#{LOCK_PARAMETER_PREFIX}/")} (#{holder}): --skip-lock runs alongside it. If no deploy is running, delete the SSM parameter #{name}.")
      end

      def release_deploy_lock(ssm, name, owner)
        return log_warn("The deploy lock #{name} is no longer ours, leaving it.") unless deploy_lock_holder(ssm, name) == owner

        with_network_retries("releasing the deploy lock #{name}") { ssm.delete_parameter({ name: name }) }
      rescue StandardError => e
        log_warn("Could not release the deploy lock (#{e.message}): delete the SSM parameter #{name} once no deploy is running.")
      end

      def hold_deploy_lock(options)
        ssm = Aws::SSM::Client.new
        name = deploy_lock_name(options)
        owner = "pid #{Process.pid} on #{Socket.gethostname}, started #{log_timestamp}"
        acquire_deploy_lock(ssm, name, owner)

        begin
          yield
        ensure
          release_deploy_lock(ssm, name, owner)
        end
      end

      def with_deploy_lock(options, &)
        return yield if dry_run?(options)

        if options[:'skip-lock']
          log('Not taking the deploy lock (--skip-lock).')
          return yield
        end

        hold_deploy_lock(options, &)
      end
    end

    module Commands
      private

      def wait_for_command_invocation(ssm, command_id, instance_id, max_attempts: SSM_MAX_POLL_ATTEMPTS, interval: SSM_POLL_INTERVAL)
        invocation = nil

        poll_until(description: "waiting for SSM command #{command_id} on #{instance_id}", max_attempts: max_attempts, interval: interval) do
          invocation = ssm.get_command_invocation({ command_id: command_id, instance_id: instance_id })
          !SSM_PENDING_STATUSES.include?(invocation.status)
        rescue Aws::SSM::Errors::InvocationDoesNotExist
          false
        end

        invocation
      end
    end

    module Reset
      private

      def reset_context(cfn, options)
        ctx = discover_cfn_stack_context(cfn, options)
        keys = ctx[:parameters].map(&:parameter_key)
        missing = REQUIRED_RESET_PARAMETERS - keys
        stop_or_report(options, "#{ctx[:stack_name]} has no #{missing.join(', ')} parameter") unless missing.empty?
        ctx.merge(reset_keys: RESET_PARAMETERS & keys)
      end

      def write_reset_parameters(names, value)
        ssm = Aws::SSM::Client.new
        response = with_network_retries('reading the current SSM values') { ssm.get_parameters({ names: names, with_decryption: true }) }
        snapshot = response.parameters.to_h { |parameter| [parameter.name, parameter.value] }
        missing = names - snapshot.keys
        raise(PreflightError, "Missing SSM parameters: #{missing.join(', ')}") unless missing.empty?

        names.each do |name|
          log("Updating SSM parameter '#{name}' with value = '#{value}'...")
          with_network_retries("updating #{name}") { ssm.put_parameter({ name: name, value: value, type: 'String', overwrite: true }) }
        end

        snapshot
      rescue StandardError, SignalException
        restore_ssm_parameters(snapshot) if snapshot
        raise
      end

      def set_standalone_instances(options, value)
        cfn = Aws::CloudFormation::Client.new
        ctx = reset_context(cfn, options)
        stack_name = ctx[:stack_name]
        snapshot = write_reset_parameters(ctx[:reset_keys].map { |key| "#{ctx[:ssm_prefix]}/#{key}" }, value)
        mark_cfn_secrets_for_previous_value!(ctx[:parameters], ctx[:secret_parameter_keys])
        log("Updating cloudformation stack #{stack_name} with #{ctx[:reset_keys].join(' and ')} at #{value}...")
        result = with_stack_ssm_rollback(stack_name, snapshot) { apply_stack_update(cfn, stack_name, ctx[:parameters]) }
        log(result == :no_updates ? "Stack #{stack_name} already has them at #{value}." : "Update completed successfully for cloudformation stack #{stack_name}.")
      end

      def reset_standalone_instances(options)
        if dry_run?(options)
          keys = reset_context(Aws::CloudFormation::Client.new, options)[:reset_keys]
          return log("DRY RUN: a real run would set #{keys.join(' and ')} to 0, update the stack, then set them to 1 and update it again.")
        end

        notify(:reset_disabling)
        set_standalone_instances(options, '0')
        notify(:reset_disabled)

        begin
          notify(:reset_enabling)
          set_standalone_instances(options, '1')
        rescue StandardError, SignalException
          log_warn("The standalone instances may still be disabled: rerun with --reset-instances, or set #{RESET_PARAMETERS.join(' and ')} to 1 and update the stack.")
          raise
        end

        notify(:reset_done)
      end
    end

    include Parameters
    include Lock
    include Commands
    include Reset
  end
end
