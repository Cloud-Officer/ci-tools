# frozen_string_literal: true

module Deploy
  module Ami
    AMI_POLL_INTERVAL = 10
    AMI_MAX_POLL_ATTEMPTS = 768
    WORKER_AMI_MAX_POLL_ATTEMPTS = 3072
    AMI_RENDER_INTERVAL = 1
    IMAGE_FAILURE_STATES = %w[failed error invalid deregistered].freeze

    public_constant :AMI_POLL_INTERVAL, :AMI_MAX_POLL_ATTEMPTS, :WORKER_AMI_MAX_POLL_ATTEMPTS, :AMI_RENDER_INTERVAL, :IMAGE_FAILURE_STATES

    module Image
      private

      def create_image(client, instance_id, image_name)
        with_network_retries("creating image #{image_name}") do
          client.create_image({ instance_id: instance_id, name: image_name }).image_id
        rescue Aws::EC2::Errors::InvalidAMINameDuplicate
          images = client.describe_images({ owners: ['self'], filters: [{ name: 'name', values: [image_name] }] }).images
          images.first&.image_id || raise
        end
      end

      def weighted_progress(pairs)
        pairs = pairs.map { |percent, _size| [percent, 1] } if pairs.sum(&:last).zero?
        pairs.sum { |percent, size| percent * size } / pairs.sum(&:last)
      end

      def snapshot_progress(client, image)
        volumes = image.block_device_mappings.filter_map(&:ebs)
        snapshot_ids = volumes.filter_map(&:snapshot_id).grep(/\Asnap-/)
        return if snapshot_ids.empty?

        snapshots = client.describe_snapshots({ snapshot_ids: snapshot_ids }).flat_map(&:snapshots).to_h { |snapshot| [snapshot.snapshot_id, snapshot] }
        pairs =
          volumes.map do |volume|
            snapshot = snapshots[volume.snapshot_id]
            [Integer(snapshot&.progress.to_s.delete('%'), 10, exception: false) || 0, snapshot&.volume_size || volume.volume_size || 0]
          end
        "#{weighted_progress(pairs)}%"
      rescue Aws::Errors::ServiceError => e
        raise if transient_error?(e)
      end

      def check_image_state(image)
        return unless IMAGE_FAILURE_STATES.include?(image.state)

        reason = image.state_reason&.message
        raise("Image #{image.image_id} creation failed#{": #{reason}" unless reason.to_s.empty?}")
      end

      def wait_for_image(client, ami_id, options)
        job = options[:ami_job]
        max_attempts = options[:instance] == 'worker' ? WORKER_AMI_MAX_POLL_ATTEMPTS : AMI_MAX_POLL_ATTEMPTS

        poll_until(description: "waiting for image #{ami_id}", max_attempts: max_attempts, interval: AMI_POLL_INTERVAL) do
          image = with_network_retries("waiting for image #{ami_id}") { client.describe_images({ image_ids: [ami_id] }).images.first }
          next false if image.nil?

          check_image_state(image)
          job&.update(state: image.state, progress: with_network_retries("reading the snapshots of #{ami_id}") { snapshot_progress(client, image) })
          image.state == 'available'
        rescue Aws::EC2::Errors::InvalidAMIIDNotFound
          false
        end
      end

      def create_ami(ec2, instance_id, instance_name, options)
        job = options[:ami_job]
        image_name = instance_name.sub('standalone', Time.now.strftime('%Y-%m-%d-%H%M%S'))
        ami_id = create_image(ec2.client, instance_id, image_name)
        job ? job.update(state: 'pending', ami_id: ami_id, name: image_name) : log("Creating image #{ami_id}...")
        wait_for_image(ec2.client, ami_id, options)
        log("Image creation completed for #{ami_id}.") unless job
        ami_id
      end
    end

    module Jobs
      private

      def parse_ami_list(value)
        value.split(',', -1).map { |ami| ami.strip.empty? || ami.strip.casecmp?('none') ? nil : ami.strip }
      end

      def requested_amis(options, names)
        amis = options[:ami] ? parse_ami_list(options[:ami]) : []
        names.each_with_index.to_h { |name, index| [name, amis[index]] }
      end

      def ami_jobs(names, standalones, options, chores = {})
        requested = requested_amis(options, names)
        names.select { |name| requested[name].nil? }
             .to_h { |name| [name, AmiJob.new(name, standalones[name].last, **chores.fetch(name, {}))] }
      end

      def with_ami_status_table(jobs)
        out = $stdout
        table = out.is_a?(TeeOutput) && out.tty? ? AmiStatusTable.new(jobs, out.console, @run_log) : AmiStatusTable.new(jobs, out)
        renderer =
          start_thread do
            loop do
              table.render
              Kernel.sleep(AMI_RENDER_INTERVAL)
            end
          end
        yield
      ensure
        renderer&.kill&.join
        table&.render
      end

      def prepare_and_create_ami(ec2, standalone, options, job)
        resize_standalone(standalone, job) if job.resize
        patch_standalone(standalone, job) if job.patch
        redeploy_and_check(standalone, job) if job.redeployment
        instance_id, instance_name = standalone
        ami_id = create_ami(ec2, instance_id, instance_name, options.merge(ami_job: job))
        job.finish(ami_id)
        ami_id
      end

      def build_ami(ec2, standalone, options, job)
        Thread.handle_interrupt(Interrupt => :never) do
          Thread.handle_interrupt(Interrupt => :immediate) { prepare_and_create_ami(ec2, standalone, options, job) }
        rescue StandardError => e
          job.mark_failed(e.message)
          raise
        ensure
          restore_standalone_size(standalone, job)
        end
      end

      def confirm_partial_ami_failure(outcomes, supplied, options)
        log_instance_outcomes(outcomes, 'AMI creation')
        failed = failed_instances(outcomes)
        built = outcomes.except(*failed).transform_values { |outcome| outcome[:value] }
        return built if failed.empty?

        message = "AMI creation failed for: #{failed.join(', ')}"
        usable = supplied.keys + built.keys
        raise(message) if usable.empty? || options[:create_ami_only] || !interactive?

        notify(:question, kind: 'partial_ami_failure', failed: failed)
        print("Continue deploying #{usable.join(', ')} only? [y/N] ")
        raise(message) unless YES_ANSWERS.include?(read_answer)

        built
      end

      def job_summaries(jobs)
        jobs.map do |name, job|
          fields = job.snapshot
          { instance: name, ami_id: fields[:ami_id], state: fields[:state] }
        end
      end

      def resolve_ami_ids(ec2, names, standalones, options, jobs = ami_jobs(names, standalones, options))
        supplied = requested_amis(options, names).compact
        return supplied if jobs.empty?

        outcomes =
          with_ami_status_table(jobs.values) do
            run_for_instances(jobs.keys, parallel: true) { |name| build_ami(ec2, standalones[name], instance_options(options, name), jobs[name]) }
          end
        notify(:amis_done, jobs: job_summaries(jobs))
        ami_ids = supplied.merge(confirm_partial_ami_failure(outcomes, supplied, options))
        names.select { |name| ami_ids.key?(name) }
             .to_h { |name| [name, ami_ids[name]] }
      end
    end

    include Image
    include Jobs
  end
end
