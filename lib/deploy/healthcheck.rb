# frozen_string_literal: true

module Deploy
  module Healthcheck
    HEALTHCHECK_TIMEOUT = 15
    HEALTHCHECK_INTERVAL = 15
    HEALTHCHECK_GIVE_UP_AFTER = 300
    CURL_STATUS_FORMAT = ['%', '{http_code}'].join

    public_constant :HEALTHCHECK_TIMEOUT, :HEALTHCHECK_INTERVAL, :HEALTHCHECK_GIVE_UP_AFTER, :CURL_STATUS_FORMAT

    module Instances
      private

      def instance_healthcheck_command(options)
        command = deploy_config.dig('profiles', options[:profile], 'instance_healthchecks', options[:instance])
        return if command.nil?
        return command if command.is_a?(String) && !command.strip.empty?

        raise(PreflightError, "The instance health check of #{options[:profile]}/#{options[:instance]} must be a shell command.")
      rescue TypeError
        raise(PreflightError, 'The profiles section of the deploy config is malformed.')
      end

      def instance_healthcheck_failures(ssm, instance_ids, command)
        sent = with_network_retries('sending the instance health check') { ssm.send_command({ instance_ids: instance_ids, document_name: 'AWS-RunShellScript', comment: 'deploy.rb: health check of the new instances', parameters: { commands: [command] } }) }

        instance_ids.filter_map do |instance_id|
          invocation = wait_for_command_invocation(ssm, sent.command.command_id, instance_id)
          "#{instance_id}: #{invocation.status} (#{invocation.response_code}) #{invocation.standard_error_content.to_s.strip}".strip unless invocation.status == 'Success'
        end
      rescue Aws::SSM::Errors::InvalidInstanceId => e
        instance_ids.map { |instance_id| "#{instance_id}: SSM cannot reach it (#{e.message})" }
      end

      def check_new_instances(rollout)
        command = instance_healthcheck_command(rollout.options)
        return if command.nil?

        name = rollout.asg[:name]
        group = describe_asg(rollout.asg_client, name)
        instance_ids = instance_ids_on(group, rollout.ami_id) & in_service_ids(group)
        raise("No instance of #{name} runs #{rollout.ami_id} to health check.") if instance_ids.empty?

        plan = healthcheck_plan(rollout.options)
        run_instance_healthcheck(Aws::SSM::Client.new, name, instance_ids, command, plan)
      end

      def run_instance_healthcheck(ssm, name, instance_ids, command, plan)
        deadline = Time.now + plan[:give_up_after]
        log("Running the instance health check on #{instance_ids.join(', ')}...")

        loop do
          failures = instance_healthcheck_failures(ssm, instance_ids, command)
          return log("Instance health check OK on #{name}.") if failures.empty?
          raise("Instance health check failed on #{name}: #{failures.join('; ')}") if Time.now >= deadline

          log_warn("Instance health check failing on #{name}: #{failures.join('; ')}, retrying in #{plan[:interval]} s...")
          sleep(plan[:interval])
        end
      end
    end

    module Urls
      private

      def print_healthcheck_plan(healthchecks)
        return if healthchecks.nil? || healthchecks[:urls].empty?

        log(
          "  then check #{healthchecks[:urls].map { |url| redacted_url(url) }
      .join(', ')}"
        )
      end

      def healthcheck_urls(config, options)
        by_environment = config.dig('profiles', options[:profile], 'healthchecks') || {}
        environment = options[:environment]
        urls = by_environment[environment] || by_environment[environment.tr('0-9', '')] || []
        raise(PreflightError, "The health checks of #{options[:profile]}/#{environment} must be a list of URLs.") unless urls.is_a?(Array) && urls.all?(String)

        urls
      rescue TypeError
        raise(PreflightError, 'The profiles section of the deploy config is malformed.')
      end

      def healthcheck_setting(retries, key, default, minimum)
        value = retries.fetch(key, default)
        raise(PreflightError, "healthcheck_retries.#{key} must be a whole number of seconds, at least #{minimum}.") unless value.is_a?(Integer) && value >= minimum

        value
      end

      def healthcheck_plan(options)
        config = deploy_config
        retries = config['healthcheck_retries'] || {}
        raise(PreflightError, 'healthcheck_retries must be a mapping.') unless retries.is_a?(Hash)

        { urls: healthcheck_urls(config, options), interval: healthcheck_setting(retries, 'interval', HEALTHCHECK_INTERVAL, 1), give_up_after: healthcheck_setting(retries, 'give_up_after', HEALTHCHECK_GIVE_UP_AFTER, 0) }
      end

      def redacted_url(url)
        uri = URI.parse(url)
        raise(URI::InvalidURIError, 'not http') unless uri.is_a?(URI::HTTP)

        uri.class.build(host: uri.host, port: uri.port, path: uri.path).to_s
      rescue URI::Error
        '<unparsable URL>'
      end

      def healthcheck_failure(url)
        out, err, status = Open3.capture3('curl', '--silent', '--show-error', '--globoff', '--proto', '=http,https', '--output', File::NULL, '--write-out', CURL_STATUS_FORMAT, '--max-time', HEALTHCHECK_TIMEOUT.to_s, '--url', url)
        return "curl failed: #{err.strip.gsub(url, redacted_url(url))}" unless status.success?

        out.start_with?('2') ? nil : "HTTP #{out}"
      rescue SystemCallError => e
        "curl could not run: #{e.message}"
      end

      def check_urls(urls)
        failures = urls.to_h { |url| [url, healthcheck_failure(url)] }
        failures.compact!
        (urls - failures.keys).each { |url| log("Health check OK: #{redacted_url(url)}") }
        failures
      end

      def retry_healthchecks(healthchecks, failures, started)
        deadline = started + healthchecks[:give_up_after]

        until failures.empty? || Time.now >= deadline
          failures.each { |url, reason| log_warn("Health check failed for #{redacted_url(url)}: #{reason}, retrying in #{healthchecks[:interval]} s...") }
          sleep(healthchecks[:interval])
          remaining = check_urls(failures.keys)
          (failures.keys - remaining.keys).each { |url| notify(:healthcheck_recovered, url: redacted_url(url), after: (Time.now - started).round) }
          failures = remaining
        end

        failures
      end

      def run_healthchecks(healthchecks, strict: false)
        return if healthchecks.nil? || healthchecks[:urls].empty?

        log('Running health checks...')
        started = Time.now
        urls = healthchecks[:urls]
        failures = check_urls(urls)
        failures.each { |url, reason| notify(:healthcheck_failing, url: redacted_url(url), reason: reason) }
        failures = retry_healthchecks(healthchecks, failures, started)

        failures.each do |url, reason|
          log_warn("WARNING: giving up on health check #{redacted_url(url)}: #{reason}")
          notify(:healthcheck_gave_up, url: redacted_url(url), reason: reason)
        end

        notify(:healthchecks_done, passed: (urls - failures.keys).map { |url| redacted_url(url) }, failed: failures.map { |url, reason| { url: redacted_url(url), reason: reason } })
        return unless strict && !failures.empty?

        failed_urls = failures.keys.map { |url| redacted_url(url) }
        raise("Health checks failed: #{failed_urls.join(', ')}")
      end
    end

    include Instances
    include Urls
  end
end
