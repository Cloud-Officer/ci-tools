# frozen_string_literal: true

module Deploy
  module Cli
    REPLACE_CONFLICTS = %i[reset-instances redeploy-latest patch-standalone resize create_ami_only type lambda_publish_version].freeze
    PLUGINS_FILE = 'plugins.yaml'
    EXIT_FAILED = 1
    EXIT_ROLLED_BACK = 2
    EXIT_NEEDS_HUMAN = 3

    public_constant :REPLACE_CONFLICTS, :PLUGINS_FILE, :EXIT_FAILED, :EXIT_ROLLED_BACK, :EXIT_NEEDS_HUMAN

    module Options
      private

      def reset_option_error(options, names)
        return unless options[:'reset-instances']
        return '--reset-instances cannot be used with --lambda_publish_version' if options[:lambda_publish_version]
        return if names.empty? || options[:'redeploy-latest'] || requested_amis(options, names).values.all?

        '--reset-instances leaves blank standalone instances: add --redeploy-latest, or --ami for every instance'
      end

      def instance_required?(options)
        !options[:'reset-instances'] || options[:'redeploy-latest'] || options[:resize] || options[:'patch-standalone']
      end

      def replace_option_error(options, names)
        return unless options[:'replace-root-volume']
        return "--replace-root-volume works on --instance #{MACOS_INSTANCE} only" unless names == [MACOS_INSTANCE]

        conflicts = REPLACE_CONFLICTS.select { |key| options[key] }
        "--replace-root-volume cannot be used with --#{conflicts.join(', --')}" unless conflicts.empty?
      end

      def plugin_option_error(options)
        unknown = Array(options[:'disable-plugins']) - Plugins.available - ['all']
        "--disable-plugins: unknown #{unknown.join(', ')} (available: all, #{Plugins.available.join(', ')})" unless unknown.empty?
      end

      def instance_list_error(options, names)
        return 'missing argument: instance' if names.empty? && instance_required?(options)
        return "--ami has #{parse_ami_list(options[:ami]).length} value(s) but --instance has #{names.length}; use none to build an AMI for an instance" if options[:ami] && parse_ami_list(options[:ami]).length != names.length
        return '--type cannot be used with more than one instance' if names.length > 1 && options[:type]

        reset_option_error(options, names) || replace_option_error(options, names) || plugin_option_error(options)
      end

      def validate_instance_list!(options)
        error = instance_list_error(options, instance_names(options))
        return if error.nil?

        warn(error)
        exit(1)
      end

      def parse_deploy_options(argv = ARGV)
        mandatory = argv.include?('--reset-instances') ? %i[environment profile] : %i[environment instance profile]
        options =
          CliMain.parse_options!(mandatory: mandatory, argv: argv) do |opts|
            opts.on('--ami ami1,none,ami2', String, 'AMI per instance, in --instance order; none builds one')
            opts.on('--create_ami_only')
            opts.on('--disable-plugins [all,plugin]', Array, 'Turn off every plugin, or the ones listed')
            opts.on('--dry-run', 'Run discovery and read-only checks, then print the planned changes')
            opts.on('--environment environment', String)
            opts.on('--instance instance1,instance2', String)
            opts.on('--type instance_type', String)
            opts.on('--lambda_publish_version function_name', String)
            opts.on('--profile profile', String)
            opts.on('--preserve_desired_capacity')
            opts.on('--patch-standalone', 'Install the pending updates on each standalone instance, rebooting it when they need it, before the redeploy and AMI')
            opts.on('--redeploy-latest', 'Rerun the latest successful user-triggered CodeDeploy deployment on each standalone instance before its AMI')
            opts.on('--replace-root-volume', "Replace the root volume of the #{MACOS_INSTANCE} standalone instance with --ami or the newest AMI of its macOS version, then redeploy")
            opts.on('--reset-instances', 'Recreate the standalone instances first; --instance is then optional')
            opts.on('--resize instance_type', String, 'Resize the standalone instances for the redeploy and AMI, then put them back')
            opts.on('--sequential_rollout')
            opts.on('--non-interactive', 'Never prompt: every question is answered no and the run stops')
            opts.on('--skip-lock', 'Run alongside another deploy of the same profile and environment')
            opts.on('--skip-other-deploy-check', 'Do not look for signs of another deploy')
            opts.on('--skip-permission-check', 'Do not check the IAM permissions this run needs')
            opts.on('--skip-rollback', 'Leave a failed rollout as it is instead of rolling back to the previous AMIs')
            opts.on('--skip_scale_down')
            opts.on('--sms', 'Send texts through the sms plugin for this run')
            opts.on('--spot_target_capacity spot_target_capacity', Integer)
          end
        options[:'disable-plugins'] ||= ['all'] if options.key?(:'disable-plugins')
        validate_instance_list!(options)
        options
      end
    end

    module Run
      private

      def run_log_settings
        settings = deploy_config['log'] || {}
        raise(PreflightError, 'The log section of the deploy config must be a mapping.') unless settings.is_a?(Hash)

        settings
      end

      def run_log_path(options, settings)
        name = "#{Time.now.strftime('%Y-%m-%d-%H%M%S')}-#{Process.pid}-#{options[:profile]}-#{options[:environment]}.log".gsub(/[^\w.-]/, '_')
        File.join(File.expand_path(settings['directory'] || File.join(deploy_directory, 'logs')), name)
      end

      def start_run_log(options)
        settings = run_log_settings
        return if dry_run?(options) || settings['enabled'] == false

        @run_log = RunLog.new(run_log_path(options, settings))
        $stdout = TeeOutput.new($stdout, @run_log)
        $stderr = TeeOutput.new($stderr, @run_log)
        log("Log: #{@run_log.path}")
      rescue SystemCallError => e
        log_warn("WARNING: no run log: #{e.message}")
      end

      def stop_run_log
        return if @run_log.nil?

        log("Log: #{@run_log.path}")
        $stdout = $stdout.console if $stdout.is_a?(TeeOutput)
        $stderr = $stderr.console if $stderr.is_a?(TeeOutput)
        @run_log.close
        @run_log = nil
      end

      def start_plugins(options)
        return if dry_run?(options)

        context = { profile: options[:profile], environment: options[:environment], instances: instance_names(options) }
        @plugins = PluginManager.load(File.join(deploy_directory, PLUGINS_FILE), options, context, method(:start_thread))
        log("Plugins: #{@plugins.names.join(', ')}") unless @plugins.names.empty?
      end

      def stop_plugins
        @plugins&.shutdown
        @plugins = nil
      end

      def deploy_from_cli(options)
        @non_interactive = options[:'non-interactive'] == true
        start_run_log(options)
        start_plugins(options)
        log('Starting deployment...')
        notify(:deploy_started)
        run_deployment(options)
      rescue PreflightError => e
        log_warn(e.message)
        notify(:deploy_aborted, reason: e.message)
        exit(EXIT_FAILED)
      rescue DeployErrors::RolledBack => e
        log_warn(e.message)
        notify(:deploy_failed, error: e.message, outcome: 'rolled_back')
        exit(EXIT_ROLLED_BACK)
      rescue DeployErrors::NeedsHuman => e
        log_warn(e.full_message)
        notify(:deploy_failed, error: e.message, outcome: 'needs_human')
        exit(EXIT_NEEDS_HUMAN)
      rescue StandardError => e
        notify(:deploy_failed, error: e.message)
        raise
      rescue SignalException
        notify(:deploy_interrupted)
        raise
      ensure
        stop_plugins
        stop_run_log
      end
    end

    include Options
    include Run
  end
end
