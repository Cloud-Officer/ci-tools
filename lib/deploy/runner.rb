# frozen_string_literal: true

module Deploy
  module Runner
    RESUME_FLAGS = %i[preserve_desired_capacity sequential_rollout skip_scale_down sms skip-lock skip-other-deploy-check skip-permission-check].freeze

    public_constant :RESUME_FLAGS

    module Deployment
      private

      def dry_run_build_step(standalone, chore)
        resize = chore[:resize]
        redeployment = chore[:redeployment]
        "  build an AMI of #{standalone.last}#{" resized to #{resize[:to]} (then back to #{resize[:from]})" if resize}#{' after installing its pending updates (and rebooting when they need it)' if chore[:patch]}#{" after redeploying #{redeployment.deployment_id}" if redeployment}"
      end

      def print_dry_run_plan(names, standalones, targets, options, chores = {})
        log('DRY RUN: nothing was changed. A real run would:')
        requested = requested_amis(options, names)
        names.each { |name| log(standalones[name] ? dry_run_build_step(standalones[name], chores.fetch(name, {})) : "  use #{requested[name]} for #{name}") }
        return if targets.nil?

        deploys = build_deploys(targets, names.to_h { |name| [name, requested[name] || "<new #{name} AMI>"] }, options).values
        current = deploys.map { |deploy| capture_ssm_snapshot(deploy) }
                         .reduce({}, :merge)
        planned_ssm_values(deploys).each { |name, value| log("  set #{name}: #{current.fetch(name, '(not set)')} -> #{value}") }
        log("  update stack #{targets[:ctx][:stack_name]}, then scale up and back down the #{names.join(', ')} groups that still have instances on a previous AMI")
      end

      def run_deployment(options)
        if options[:profile]
          log("Setting profile '#{options[:profile]}'...")
          Aws.config.update({ profile: options[:profile] })
        end

        configure_aws_retries
        check_permissions(options, check_credentials(options))

        if options[:lambda_publish_version]
          return log("DRY RUN: a real run would publish lambda #{options[:environment]}-#{options[:lambda_publish_version]}.") if dry_run?(options)

          publish_lambda_and_update_cloudfront(options)
          notify(:lambda_published, function: options[:lambda_publish_version])
          return
        end

        with_deploy_lock(options) { options[:'replace-root-volume'] ? replace_root_volume(options) : deploy_instances(options) }
      end

      def reset_before_deploy(names, options)
        return unless options[:'reset-instances']

        check_for_other_deploys(names, {}, nil, options) unless dry_run?(options)
        reset_standalone_instances(options)
      end

      def deploy_instances(options)
        names = instance_names(options)
        reset_before_deploy(names, options)
        return log('No instance to deploy.') if names.empty?

        to_build = names.select { |name| requested_amis(options, names)[name].nil? }
        ami_only = options[:create_ami_only] && !to_build.empty?
        ec2 = Aws::EC2::Resource.new unless to_build.empty?
        standalones = map_instances(to_build) { |name| find_standalone_instance(ec2, instance_options(options, name)) }
        targets = discover_deploy_targets(names, options) unless ami_only
        check_for_other_deploys(names, standalones, targets, options)
        check_standalones(standalones, options)
        chores = plan_standalone_chores(standalones, options)
        healthchecks = healthcheck_plan(options) unless ami_only
        names.each { |name| instance_healthcheck_command(instance_options(options, name)) } unless ami_only

        if dry_run?(options)
          print_dry_run_plan(names, standalones, targets, options, chores)
          return print_healthcheck_plan(healthchecks)
        end

        jobs = ami_jobs(names, standalones, options, chores)

        with_resume_command(names, jobs, options) do
          ami_ids = resolve_ami_ids(ec2, names, standalones, options, jobs)
          if ami_only
            notify(:amis_ready, jobs: job_summaries(jobs))
            next log('Exiting now as --create_ami_only was supplied.')
          end

          deploy_to_targets(targets, ami_ids, options, healthchecks)
          notify(:deploy_succeeded)
        end
      end
    end

    module Resume
      private

      def resume_command(names, ami_ids, options)
        selected = names.select { |name| ami_ids.key?(name) }
        args = [
          $PROGRAM_NAME,
          '--environment',
          options[:environment],
          '--profile',
          options[:profile],
          '--instance',
          selected.join(','),
          '--ami',
          selected.map { |name| ami_ids[name] }
                  .join(',')
        ]
        args += ['--type', options[:type]] if options[:type]
        args += ['--spot_target_capacity', options[:spot_target_capacity].to_s] if options[:spot_target_capacity]
        args += RESUME_FLAGS.filter_map { |flag| "--#{flag}" if options[flag] }
        args += ['--disable-plugins', options[:'disable-plugins'].join(',')] if options[:'disable-plugins']
        Shellwords.join(args.compact)
      end

      def print_resume_command(names, jobs, options)
        built =
          jobs.select { |_name, job| job.available? }
              .transform_values { |job| job.snapshot[:ami_id] }
        return if built.empty?

        log_warn("To deploy the AMIs already built:\n  #{resume_command(names, requested_amis(options, names).compact.merge(built), options)}")
        pending = jobs.values.filter_map { |job| "#{job.instance} (#{job.snapshot[:ami_id]})" if job.pending? }
        log_warn("Still being created: #{pending.join(', ')}") unless pending.empty?
      end

      def with_resume_command(names, jobs, options)
        yield
      rescue StandardError, SignalException
        print_resume_command(names, jobs, options)
        raise
      end
    end

    include Deployment
    include Resume
  end
end
