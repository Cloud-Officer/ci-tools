# frozen_string_literal: true

module Deploy
  module Preflight
    ACTIVE_DEPLOYMENT_STATUSES = %w[Created Queued InProgress Baking Ready].freeze
    REFUSED_CREDENTIAL_CODES = %w[InvalidClientTokenId InvalidAccessKeyId SignatureDoesNotMatch AuthFailure UnrecognizedClientException IncompleteSignature InvalidSignatureException InvalidToken].freeze
    EXPIRED_CREDENTIAL_CODES = %w[ExpiredToken ExpiredTokenException RequestExpired TokenRefreshRequired].freeze

    PROFILE_ERRORS = [
      Aws::Errors::NoSuchProfileError,
      Aws::Errors::MissingCredentialsError,
      Aws::Errors::MissingRegionError,
      Aws::Errors::NoSourceProfileError,
      Aws::Errors::NoSourceCredentialsError,
      Aws::Errors::InvalidCredentialSourceError,
      Aws::Errors::InvalidProcessCredentialsPayload,
      Aws::Errors::InvalidSSOCredentials,
      Aws::Errors::InvalidSSOToken
    ].freeze

    public_constant :ACTIVE_DEPLOYMENT_STATUSES, :REFUSED_CREDENTIAL_CODES, :EXPIRED_CREDENTIAL_CODES, :PROFILE_ERRORS

    module Credentials
      private

      def credentials_problem(error)
        detail = error.message.lines.first.to_s.strip
        return "it is missing or incomplete in the AWS configuration (#{detail})" if PROFILE_ERRORS.any? { |kind| error.is_a?(kind) }
        return unless error.is_a?(Aws::Errors::ServiceError)
        return "its session has expired (#{detail})" if EXPIRED_CREDENTIAL_CODES.include?(error.code)

        "AWS refused its credentials (#{detail})" if REFUSED_CREDENTIAL_CODES.include?(error.code)
      end

      def check_credentials(options)
        AwsSso.with_sign_in(options[:profile]) { Aws::STS::Client.new.get_caller_identity.arn }
      rescue AwsSso::SessionExpired => e
        raise(PreflightError, "Cannot use profile '#{options[:profile]}': #{e.message}.", cause: nil)
      rescue *PROFILE_ERRORS, Aws::Errors::ServiceError => e
        problem = credentials_problem(e)
        raise if problem.nil?

        raise(PreflightError, "Cannot use profile '#{options[:profile]}': #{problem}.", cause: nil)
      end

      def confirm_unchecked_permissions(options, reason)
        log_warn("Could not check your permissions: #{reason}")
        return log_warn('DRY RUN: a real run would ask whether to continue, and stop without a terminal.') if dry_run?(options)

        raise(PreflightError, "Could not check your permissions (#{reason}): rerun with --skip-permission-check to go without.", cause: nil) unless interactive?

        notify(:question, kind: 'permissions_unchecked')
        confirm_or_abort('Continue without the permission check? [y/N] ', 'Permissions could not be checked, aborted.')
      end

      def report_missing_permissions(options, arn, needs, denied)
        missing =
          needs.transform_values { |actions| actions & denied }
               .reject { |_purpose, actions| actions.empty? }
        return log("#{arn} has the permissions this run needs.") if missing.empty?

        lines = missing.map { |purpose, actions| "  #{actions.join(', ')} (#{purpose})" }
        stop_or_report(options, "#{arn} is missing permissions:\n#{lines.join("\n")}\nA permission limited to some resources reads as missing: rerun with --skip-permission-check if this list is wrong.")
      end

      def check_permissions(options, caller_arn)
        return log('Not checking permissions (--skip-permission-check).') if options[:'skip-permission-check']

        names = instance_names(options)
        instance_checks = names.any? { |name| instance_healthcheck_command(instance_options(options, name)) }
        needs = DeployPermissions.required(options, load_balanced: names.any? { |name| load_balanced_instance?(name) }, building: requested_amis(options, names).value?(nil), instance_checks: instance_checks)
        log('Checking permissions...')
        iam = Aws::IAM::Client.new
        arn = DeployPermissions.simulation_arn(iam, caller_arn)
        return confirm_unchecked_permissions(options, "#{caller_arn} has no policies to simulate") if arn.nil?

        report_missing_permissions(options, arn, needs, DeployPermissions.denied(iam, arn, needs.values.reduce([], :|)))
      rescue Aws::IAM::Errors::ServiceError => e
        confirm_unchecked_permissions(options, e.message)
      end
    end

    module OtherDeploys
      private

      def active_deployments(names, environment)
        codedeploy = Aws::CodeDeploy::Client.new
        group = codedeploy_group_for(environment)

        names.flat_map do |name|
          ids = codedeploy.list_deployments({ application_name: name, deployment_group_name: group, include_only_statuses: ACTIVE_DEPLOYMENT_STATUSES }).flat_map(&:deployments)
          ids.map { |id| { instance: name, id: id, targets: deployment_instance_ids(codedeploy, id) } }
        rescue Aws::CodeDeploy::Errors::ApplicationDoesNotExistException, Aws::CodeDeploy::Errors::DeploymentGroupDoesNotExistException
          []
        end
      end

      def pending_images(standalones)
        return [] if standalones.empty?

        filters = [{ name: 'source-instance-id', values: standalones.values.map(&:first) }, { name: 'state', values: ['pending'] }]
        Aws::EC2::Client.new.describe_images({ owners: ['self'], filters: filters }).images.map { |image| "#{image.image_id} (#{image.name})" }
      end

      def confirm_other_deploys(hints, options)
        return if hints.empty?

        hints.each { |hint| log_warn("WARNING: #{hint}") }
        return log_warn('DRY RUN: a real run would ask whether to continue, and stop without a terminal.') if dry_run?(options)

        raise(PreflightError, "Someone else may be deploying: #{hints.join('; ')}. Rerun with --skip-other-deploy-check to deploy anyway.") unless interactive?

        notify(:question, kind: 'other_deploy')
        confirm_or_abort('Someone else may be deploying. Continue anyway? [y/N] ', 'Someone else may be deploying, aborted.')
      end

      def check_for_other_deploys(names, standalones, targets, options)
        return log('Not checking for other deploys (--skip-other-deploy-check).') if options[:'skip-other-deploy-check']

        deployments = active_deployments(names, options[:environment])
        imaging, others = deployments.partition { |deployment| deployment[:targets].include?(standalones.dig(deployment[:instance], 0)) }
        unless imaging.empty?
          stop_or_report(
            options,
            "CodeDeploy is deploying to #{imaging.map { |deployment| "#{standalones[deployment[:instance]].last} (#{deployment[:id]})" }
      .join(', ')}: wait for it before building the AMI."
          )
        end

        hints = others.map { |deployment| "CodeDeploy #{deployment[:id]} is running for #{deployment[:instance]}" }
        hints += pending_images(standalones).map { |image| "AMI #{image} is still being created" }
        stack = targets && targets[:ctx]
        hints << "stack #{stack[:stack_name]} is #{stack[:stack_status]}" if stack && stack[:stack_status].to_s.end_with?('_IN_PROGRESS')
        confirm_other_deploys(hints, options)
      end

      def environment_stacks(cfn, environment)
        summaries = with_network_retries("listing the #{environment} stacks") { cfn.list_stacks({ stack_status_filter: ACTIVE_STACK_STATUSES }).flat_map(&:stack_summaries) }
        pattern = /\A#{Regexp.escape(environment)}(-|\z)/
        summaries.select { |summary| summary.stack_name.match?(pattern) }
                 .to_h { |summary| [summary.stack_name, summary.stack_status] }
      end

      def describe_stack_states(stacks)
        stacks.map { |name, status| "#{name} is #{status}" }
              .join(', ')
      end

      def failed_stacks(stacks)
        stacks.select { |_name, status| status.end_with?('FAILED') }
      end

      def wait_for_environment_stacks(environment)
        cfn = Aws::CloudFormation::Client.new
        deadline = Time.now + STACK_WAIT_TIMEOUT

        loop do
          stacks = environment_stacks(cfn, environment)
          failed = failed_stacks(stacks)
          raise("#{describe_stack_states(failed)}: fix it before CodeDeploy runs") unless failed.empty?

          busy = stacks.select { |_name, status| status.end_with?('IN_PROGRESS') }
          return if busy.empty?
          raise("Timed out waiting for #{describe_stack_states(busy)}") if Time.now > deadline

          yield(busy)
          sleep(POLL_INTERVAL)
        end
      end

      def check_environment_stacks(standalones, options)
        cfn = Aws::CloudFormation::Client.new
        environments = standalones.map { |name, standalone| standalone_environment(name, standalone.last) }
        environments.uniq!

        environments.each do |environment|
          failed = failed_stacks(environment_stacks(cfn, environment))
          stop_or_report(options, "#{describe_stack_states(failed)}: fix it before CodeDeploy runs") unless failed.empty?
        end
      end
    end

    include Credentials
    include OtherDeploys
  end
end
