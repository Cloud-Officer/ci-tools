#!/usr/bin/env ruby
#
# Original author: Yves Desgagne (Cloud Officer)
# Pre-flight checks, notifications and recovery: Tommy Lacroix (https://github.com/tlacroix)
# MIT License, see LICENSE
#
# https://docs.aws.amazon.com/sdk-for-ruby

# frozen_string_literal: true

require_relative 'lib/deploy'

# :nocov:
if __FILE__ == $PROGRAM_NAME
  CliMain.run! do
    deploy_from_cli(parse_deploy_options)
  end
end
# :nocov:
