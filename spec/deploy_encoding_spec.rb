# frozen_string_literal: true

require 'open3'
require 'rbconfig'

module DeployEncoding; end

RSpec.describe(DeployEncoding) do
  let(:script) do
    <<~RUBY
      require './deploy'
      ssm = Aws::SSM::Client.new(stub_responses: true, region: 'ca-central-1')
      ssm.stub_responses(:get_command_invocation, { status: 'Success', standard_error_content: "\\u2714 upgraded\\n" })
      print(ssm.get_command_invocation({ command_id: 'c', instance_id: 'i' }).standard_error_content.strip)
    RUBY
  end

  it 'reads UTF-8 command output under a C locale', :aggregate_failures do
    output, status = Open3.capture2e({ 'LANG' => 'C', 'LC_ALL' => 'C' }, RbConfig.ruby, '-e', script)
    expect(status).to(be_success)
    expect(output.force_encoding(Encoding::UTF_8)).to(end_with('✔ upgraded'))
  end
end
