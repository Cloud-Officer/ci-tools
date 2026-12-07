# frozen_string_literal: true

require 'aws-sdk-autoscaling'
require 'aws-sdk-cloudformation'
require 'aws-sdk-cloudfront'
require 'aws-sdk-codedeploy'
require 'aws-sdk-core'
require 'aws-sdk-ec2'
require 'aws-sdk-elasticloadbalancingv2'
require 'aws-sdk-iam'
require 'aws-sdk-lambda'
require 'aws-sdk-ssm'
require 'json'
require 'open3'
require 'securerandom'
require 'shellwords'
require 'socket'
require 'time'
require 'uri'
require 'yaml'
require_relative 'ami_job'
require_relative 'ami_status_table'
require_relative 'aws_sso'
require_relative 'cli_main'
require_relative 'deploy/ami'
require_relative 'deploy/cli'
require_relative 'deploy/cloudfront'
require_relative 'deploy/core'
require_relative 'deploy/healthcheck'
require_relative 'deploy/preflight'
require_relative 'deploy/rollout'
require_relative 'deploy/root_volume'
require_relative 'deploy/runner'
require_relative 'deploy/ssm'
require_relative 'deploy/standalone'
require_relative 'deploy_errors'
require_relative 'deploy_permissions'
require_relative 'plugin_manager'
require_relative 'plugins'
require_relative 'run_log'
require_relative 'tee_output'

module Deploy
  MODULES = [Core, Preflight, Ssm, Cloudfront, Ami, Rollout, Healthcheck, Standalone, RootVolume, Runner, Cli].freeze
  public_constant :MODULES
end

Object.include(*Deploy::MODULES)
