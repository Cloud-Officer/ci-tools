# frozen_string_literal: true

module Deploy
  module Core
    # Timing constants for polling and warmup periods
    POLL_INTERVAL = 15      # Seconds between status checks
    MAX_POLL_ATTEMPTS = 120 # Max polling attempts (30 minutes at 15-second intervals)
    YES_ANSWERS = %w[y yes].freeze
    AWS_MAX_ATTEMPTS = 8
    AWS_THROTTLING_CODES = %w[Throttling ThrottlingException RequestLimitExceeded TooManyRequestsException RequestThrottled].freeze
    NETWORK_RETRY_TIMEOUT = 1800
    NETWORK_RETRY_MAX_DELAY = 60
    class PreflightError < StandardError; end

    public_constant :POLL_INTERVAL, :MAX_POLL_ATTEMPTS, :YES_ANSWERS, :AWS_MAX_ATTEMPTS, :AWS_THROTTLING_CODES, :NETWORK_RETRY_TIMEOUT, :NETWORK_RETRY_MAX_DELAY, :PreflightError

    module Logging
      private

      def log_timestamp
        Time.now.strftime('%Y-%m-%d %H:%M:%S')
      end

      def log_tag
        tag = Thread.current[:deploy_log_tag]
        tag.nil? ? '' : "[#{tag}] "
      end

      def log(message)
        puts("#{log_timestamp} #{log_tag}#{message}")
      end

      def log_warn(message)
        warn("#{log_timestamp} #{log_tag}#{message}")
      end

      def with_log_tag(tag)
        previous = Thread.current[:deploy_log_tag]
        Thread.current[:deploy_log_tag] = tag
        yield
      ensure
        Thread.current[:deploy_log_tag] = previous
      end

      def dry_run?(options)
        options[:'dry-run'] == true
      end

      def stop_or_report(options, message)
        raise(PreflightError, message) unless dry_run?(options)

        log_warn("DRY RUN: a real run would stop here: #{message}")
      end

      def interactive?
        !@non_interactive && $stdin.tty?
      end

      def read_answer
        answer = $stdin.gets.to_s
        @run_log&.write(answer.end_with?("\n") ? answer : "#{answer}\n")
        answer.strip.downcase
      end

      def notify(event, **payload)
        @plugins&.emit(event, payload)
      end

      def confirm_or_abort(prompt, abort_message)
        print(prompt)
        raise(PreflightError, abort_message) unless YES_ANSWERS.include?(read_answer)
      end
    end

    module Threads
      private

      def instance_names(options)
        names = options[:instance].to_s.split(',').filter_map { |name| name.strip unless name.strip.empty? }
        names.uniq!
        names
      end

      def instance_options(options, name)
        options.merge(instance: name)
      end

      def map_instances(names)
        names.to_h { |name| [name, with_log_tag(names.one? ? nil : name) { yield(name) }] }
      end

      def capture_instance_outcome(name, tagged: true)
        with_log_tag(tagged ? name : nil) do
          { value: yield(name) }
        rescue StandardError => e
          log_warn("Failed: #{e.full_message}")
          { error: e }
        end
      end

      def join_quietly(thread)
        thread.join
      rescue StandardError, SignalException
        return unless thread.alive?

        log_warn('Still waiting for the interrupted AMI builds to clean up...')
        retry
      end

      def collect_thread_outcomes(threads)
        threads.transform_values(&:value)
      rescue SignalException
        threads.values.select(&:alive?).each { |thread| thread.raise(Interrupt) }
        threads.each_value { |thread| join_quietly(thread) }
        raise
      end

      def start_thread
        Thread.new do # rubocop:disable ThreadSafety/NewThread
          Thread.current.report_on_exception = false
          yield
        end
      end

      def run_instances_in_parallel(names, &)
        threads = names.to_h { |name| [name, start_thread { capture_instance_outcome(name, tagged: !names.one?, &) }] }

        collect_thread_outcomes(threads)
      end

      def run_for_instances(names, parallel:, &)
        return run_instances_in_parallel(names, &) if parallel

        names.to_h { |name| [name, capture_instance_outcome(name, tagged: !names.one?, &)] }
      end

      def log_instance_outcomes(outcomes, label)
        outcomes.each do |name, outcome|
          if outcome.key?(:error)
            log_warn("#{label} for #{name}: FAILED - #{outcome[:error].message}")
          else
            log("#{label} for #{name}: OK")
          end
        end
      end

      def failed_instances(outcomes)
        outcomes.select { |_name, outcome| outcome.key?(:error) }
                .keys
      end

      def report_instance_outcomes(outcomes, label)
        log_instance_outcomes(outcomes, label)
        failed = failed_instances(outcomes)
        raise("#{label} failed for: #{failed.join(', ')}") unless failed.empty?
      end

      def deploy_each(names, parallel:, label:, &)
        return { names.first => yield(names.first) } if names.one?

        outcomes = run_for_instances(names, parallel: parallel, &)
        report_instance_outcomes(outcomes, label)
        outcomes.transform_values { |outcome| outcome[:value] }
      end
    end

    module Retries
      private

      def poll_until(description:, max_attempts: MAX_POLL_ATTEMPTS, interval: POLL_INTERVAL)
        attempts = 0
        loop do
          break if yield
          raise("Timed out #{description}") if (attempts += 1) >= max_attempts

          sleep(interval)
        end
      end

      def server_error_status?(status)
        !status.nil? && status >= 500
      end

      def transient_error?(error)
        case error
        when Seahorse::Client::NetworkingError, SocketError, Timeout::Error, IOError, SystemCallError, OpenSSL::SSL::SSLError then true
        when Aws::Errors::ServiceError then AWS_THROTTLING_CODES.include?(error.code) || server_error_status?(error.context&.http_response&.status_code)
        else false
        end
      end

      def with_network_retries(description, deadline: Time.now + NETWORK_RETRY_TIMEOUT)
        attempt = 0

        begin
          yield
        rescue StandardError => e
          raise unless transient_error?(e) && Time.now < deadline

          delay = [5 * (2**attempt), NETWORK_RETRY_MAX_DELAY].min
          attempt += 1
          log_warn("Network problem #{description} (#{e.class}: #{e.message}), retrying in #{delay} s...")
          sleep(delay)
          retry
        end
      end

      def configure_aws_retries
        Aws.config.update({ retry_mode: 'standard', max_attempts: AWS_MAX_ATTEMPTS })
      end
    end

    module Config
      private

      def environment_pattern(environment)
        escaped = Regexp.escape(environment)
        environment.match?(/\d\z/) ? escaped : "#{escaped}\\d*"
      end

      def single_match!(matches, description)
        raise("Unable to find #{description}") if matches.empty?
        raise("Multiple #{description}s match: #{matches.keys.join(', ')}") if matches.length > 1

        matches.first
      end

      def deploy_directory
        File.join(Dir.home, '.deploy')
      end

      def deploy_config
        path = File.join(deploy_directory, 'config.yaml')
        return {} unless File.exist?(path)

        config = YAML.safe_load_file(path) || {}
        raise(PreflightError, "#{path} must be a mapping.") unless config.is_a?(Hash)

        config
      rescue Psych::Exception => e
        raise(PreflightError, "#{path} is invalid: #{e.message}")
      end
    end

    include Logging
    include Threads
    include Retries
    include Config
  end
end
