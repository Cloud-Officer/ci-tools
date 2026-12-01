# frozen_string_literal: true

module DeployEarlySnapshot; end

RSpec.describe(DeployEarlySnapshot) do
  let(:ec2)         { Aws::EC2::Client.new(stub_responses: true, retry_limit: 0)   }
  let(:image_maker) { Aws::EC2::Resource.new(client: ec2)                          }
  let(:standalone)  { %w[i-api api-beta1-standalone]                               }
  let(:job)         { AmiJob.new('api', standalone.last, redeployment: :previous)  }

  before do
    allow(self).to(receive(:sleep))
    allow(self).to(receive(:log_warn))
    stub_instance([{ device_name: '/dev/sda1', ebs: { volume_id: 'vol-root' } }, { device_name: '/dev/sdb', ebs: { volume_id: 'vol-data' } }])
    ec2.stub_responses(:create_snapshot, { snapshot_id: 'snap-early' })
    ec2.stub_responses(:describe_snapshots, { snapshots: [] })
  end

  def stub_instance(mappings)
    ec2.stub_responses(:describe_instances, { reservations: [{ instances: [{ instance_id: 'i-api', root_device_name: '/dev/sda1', block_device_mappings: mappings }] }] })
  end

  def calls(operation)
    ec2.api_requests.filter_map { |request| request[:params] if request[:operation_name] == operation }
  end

  def interrupt_and_wait(thread, reached)
    reached.pop
    thread.raise(Interrupt)
    join_quietly(thread)
  end

  def deleted
    calls(:delete_snapshot).map { |params| params[:snapshot_id] }
  end

  describe '#start_early_snapshot' do
    it 'snapshots only the tagged root volume', :aggregate_failures do
      start_early_snapshot(ec2, standalone, job)
      expect(calls(:create_snapshot).map { |params| params[:volume_id] }).to(eq(['vol-root']))
      expect(calls(:create_snapshot).first[:tag_specifications].first).to(include(resource_type: 'snapshot', tags: [{ key: EARLY_SNAPSHOT_TAG, value: 'api-beta1-standalone' }]))
    end

    it 'records the snapshot on the job' do
      start_early_snapshot(ec2, standalone, job)
      expect(job.snapshot[:early_snapshot]).to(eq({ volume_id: 'vol-root', snapshot_id: 'snap-early' }))
    end

    it 'warns and goes on when the snapshot is refused', :aggregate_failures do
      ec2.stub_responses(:create_snapshot, 'UnauthorizedOperation')
      expect { start_early_snapshot(ec2, standalone, job) }
        .not_to(raise_error)
      expect(self).to(have_received(:log_warn).with(/No early snapshot of api-beta1-standalone/))
    end

    it 'warns when the instance has no root volume', :aggregate_failures do
      stub_instance([])
      start_early_snapshot(ec2, standalone, job)
      expect(calls(:create_snapshot)).to(be_empty)
      expect(self).to(have_received(:log_warn).with(/has no root volume/))
    end
  end

  describe '#clean_up_early_snapshots' do
    it 'does nothing without an early snapshot' do
      clean_up_early_snapshots(image_maker, job)
      expect(ec2.api_requests).to(be_empty)
    end

    it 'deletes a snapshot that is not listed yet' do
      job.update(early_snapshot: { volume_id: 'vol-root', snapshot_id: 'snap-early' })
      clean_up_early_snapshots(image_maker, job)
      expect(deleted).to(eq(['snap-early']))
    end

    it 'deletes a snapshot whose create response was lost' do
      job.update(early_snapshot: { volume_id: 'vol-root' })
      ec2.stub_responses(:describe_snapshots, { snapshots: [{ snapshot_id: 'snap-lost' }] })
      clean_up_early_snapshots(image_maker, job)
      expect(deleted).to(eq(['snap-lost']))
    end

    it 'lists only the tagged snapshots of the volume' do
      job.update(early_snapshot: { volume_id: 'vol-root' })
      clean_up_early_snapshots(image_maker, job)
      expect(calls(:describe_snapshots).first).to(eq({ owner_ids: ['self'], filters: [{ name: 'volume-id', values: ['vol-root'] }, { name: 'tag-key', values: [EARLY_SNAPSHOT_TAG] }] }))
    end

    it 'deletes the known snapshot when the listing fails' do
      job.update(early_snapshot: { volume_id: 'vol-root', snapshot_id: 'snap-early' })
      ec2.stub_responses(:describe_snapshots, 'UnauthorizedOperation')
      clean_up_early_snapshots(image_maker, job)
      expect(deleted).to(eq(['snap-early']))
    end

    it 'deletes nothing when the listing fails and no snapshot is known' do
      job.update(early_snapshot: { volume_id: 'vol-root' })
      ec2.stub_responses(:describe_snapshots, 'UnauthorizedOperation')
      clean_up_early_snapshots(image_maker, job)
      expect(deleted).to(be_empty)
    end

    it 'accepts a snapshot that is already gone' do
      job.update(early_snapshot: { volume_id: 'vol-root', snapshot_id: 'snap-early' })
      ec2.stub_responses(:delete_snapshot, 'InvalidSnapshot.NotFound')
      clean_up_early_snapshots(image_maker, job)
      expect(self).not_to(have_received(:log_warn))
    end

    it 'prints the command when the deletion is refused' do
      job.update(early_snapshot: { volume_id: 'vol-root', snapshot_id: 'snap-early' })
      ec2.stub_responses(:delete_snapshot, 'UnauthorizedOperation')
      clean_up_early_snapshots(image_maker, job)
      expect(self).to(have_received(:log_warn).with(/aws ec2 delete-snapshot .*--snapshot-id snap-early/))
    end
  end

  describe '#build_ami' do
    before { allow(self).to(receive_messages(redeploy_and_check: nil, create_ami: 'ami-new')) }

    def build
      build_ami(image_maker, standalone, {}, job)
    end

    it 'deletes the early snapshot only once the AMI is available' do
      allow(self).to(receive(:create_ami)) { deleted.empty? ? 'ami-new' : raise('deleted too early') }
      build
      expect(deleted).to(eq(['snap-early']))
    end

    it 'deletes the early snapshot after a failed redeploy', :aggregate_failures do
      allow(self).to(receive(:redeploy_and_check).and_raise('ValidateService failed'))
      expect { build }
        .to(raise_error('ValidateService failed'))
      expect(deleted).to(eq(['snap-early']))
    end

    it 'deletes the early snapshot when the build is interrupted' do
      started = Queue.new
      allow(self).to(receive(:create_ami)) { started.push(true) && Queue.new.pop }
      interrupt_and_wait(start_thread { build }, started)
      expect(deleted).to(eq(['snap-early']))
    end

    it 'builds the AMI when the early snapshot fails' do
      ec2.stub_responses(:create_snapshot, 'UnauthorizedOperation')
      expect(build).to(eq('ami-new'))
    end

    it 'builds the AMI when the cleanup fails' do
      ec2.stub_responses(:delete_snapshot, 'UnauthorizedOperation')
      expect(build).to(eq('ami-new'))
    end

    it 'takes no early snapshot without a redeployment' do
      build_ami(image_maker, standalone, {}, AmiJob.new('api', standalone.last))
      expect(calls(:create_snapshot)).to(be_empty)
    end
  end
end
