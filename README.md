# ci-tools [![Build](https://github.com/Cloud-Officer/ci-tools/actions/workflows/build.yml/badge.svg)](https://github.com/Cloud-Officer/ci-tools/actions/workflows/build.yml)

## Table of Contents

* [Introduction](#introduction)
  * [Features](#features)
* [Installation](#installation)
  * [Verification](#verification)
* [Usage](#usage)
  * [generate-codeowners](#generate-codeowners)
    * [Examples](#examples)
  * [cycle-keys](#cycle-keys)
    * [Usage cycle-keys](#usage-cycle-keys)
    * [Examples cycle-keys](#examples-cycle-keys)
  * [deploy](#deploy)
    * [Usage deploy](#usage-deploy)
    * [Examples deploy](#examples-deploy)
  * [encrypt-logs](#encrypt-logs)
    * [Usage encrypt-logs](#usage-encrypt-logs)
    * [Examples encrypt-logs](#examples-encrypt-logs)
  * [linters](#linters)
    * [Examples linters](#examples-linters)
  * [ssm-jump](#ssm-jump)
    * [Usage ssm-jump](#usage-ssm-jump)
    * [Examples ssm-jump](#examples-ssm-jump)
      * [Use as an SSH ProxyCommand](#use-as-an-ssh-proxycommand)
      * [Copy files to an instance (scp / rsync)](#copy-files-to-an-instance-scp--rsync)
      * [EC2 Mac instances](#ec2-mac-instances)
    * [Windows Installation](#windows-installation)
  * [sync-jira-release](#sync-jira-release)
    * [Usage sync-jira-release](#usage-sync-jira-release)
    * [Examples sync-jira-release](#examples-sync-jira-release)
  * [brew-resources](#brew-resources)
    * [Examples brew-resources](#examples-brew-resources)
* [Contributing](#contributing)

## Introduction

This is a collection of tools to run locally or on a CI pipeline. These tools are designed for DevOps engineers and developers working with AWS infrastructure and CI/CD pipelines.

### Features

* **generate-codeowners** - Automatically generate `.github/CODEOWNERS` files from repository structure
* **cycle-keys** - Rotate AWS IAM access keys safely with automatic credential file updates
* **deploy** - Automate ASG, spot fleet, and Lambda deployments on AWS
* **encrypt-logs** - Encrypt CloudWatch log groups with KMS keys and set retention policies
* **linters** - Auto-detect file types and run appropriate linters with automatic installation
* **ssm-jump** - Open SSM connections to EC2 instances without VPN using instance name, ID, or IP
* **sync-jira-release** - Synchronize Jira releases with GitHub pull requests between git tags
* **brew-resources** - Generate Homebrew formula `resource` blocks with SHA256 checksums from a `Gemfile.lock`

## Installation

Required:

* Ruby >= 4.0 and Bundler — for `deploy.rb`, `cycle-keys.rb`, `encrypt-logs.rb`, `brew-resources.rb`

Required by individual scripts:

* [AWS CLI](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html) — `ssm-jump`
* [Session Manager plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html) — `ssm-jump` (required by `aws ssm start-session`)
* [jq](https://jqlang.github.io/jq/) — `ssm-jump`, `generate-codeowners`
* [GitHub CLI (`gh`)](https://cli.github.com/) — `sync-jira-release` (the `jira` CLI is auto-installed on first run)
* [`github-build`](https://github.com/Cloud-Officer/github-build) — `generate-codeowners` (used to resolve ignored folders; not installed in the Docker image, so run `generate-codeowners` with `GHB_IGNORED_EXCLUDES` set instead)
* Bash >= 4 — `linters` (macOS ships Bash 3.2; the script re-execs under a newer Bash if one is installed, otherwise install it with `brew install bash`)
* Go and `pipx` — `linters` (only when it self-installs Go-based linters such as actionlint, golangci-lint and protolint, or pipx-based ones such as cfn-lint and semgrep; on Linux `pipx` is bootstrapped through `apt` when missing)
* RubyGems (`gem`) — `linters` (only when it self-installs rubocop, or brakeman for Rails apps that carry a `config/brakeman.yml`)

Run `bundle install` to install Ruby dependencies, then run the commands.

### Verification

```bash
ruby --version
bundle --version
bash --version
aws --version
jq --version
gh --version
```

You can install via [Homebrew](https://github.com/Cloud-Officer/homebrew-ci).

You can use the [Docker images](https://hub.docker.com/r/ydesgagne/ci-tools).

The examples below invoke the Ruby scripts by file name (`brew-resources.rb`, `cycle-keys.rb`, `deploy.rb`, `encrypt-logs.rb`), which is how they are run from a source checkout. The Homebrew formula and the Docker image put them on `PATH` without the `.rb` suffix, so use `brew-resources`, `cycle-keys`, `deploy` and `encrypt-logs` there. The Docker image also puts `generate-codeowners`, `linters` and `ssm-jump` on `PATH`; `sync-jira-release` is copied into the image at `/home/citools/ci-tools/sync-jira-release` but is not on `PATH`.

## Usage

### generate-codeowners

This script generates the `.github/CODEOWNERS` file. It must be executed from the root of a repository.

#### Examples

```bash
generate-codeowners '@build_owner_GitHub_id' '@default_owner_GitHub_id'
```

### cycle-keys

This script reads your `~/.aws/credentials` file (or the file `AWS_SHARED_CREDENTIALS_FILE` names), creates a new key if the current one is too old, saves it in
that file, and disables and deletes the other one. A profile that signs in with AWS SSO has no access key, so
the script says so and exits successfully.

#### Usage cycle-keys

```bash
Usage: cycle-keys.rb options

options
        --profile profile
        --username username
        --force
    -h, --help                       Print this help message
```

#### Examples cycle-keys

```bash
cycle-keys.rb --profile in --username user@example.com
cycle-keys.rb --profile in --username user@example.com --force
```

### deploy

Automate the ASG, spot fleet and Lambda deployments on AWS.

#### Usage deploy

```bash
Usage: deploy.rb options

options
        --ami ami1,none,ami2         AMI per instance, in --instance order; none builds one
        --create_ami_only
        --disable-plugins [all,plugin]
                                     Turn off every plugin, or the ones listed
        --dry-run                    Run discovery and read-only checks, then print the planned changes
        --environment environment
        --instance instance1,instance2
        --type instance_type
        --lambda_publish_version function_name
        --profile profile
        --preserve_desired_capacity
        --patch-standalone           Install the pending updates on each standalone instance, rebooting it when they need it, before the redeploy and AMI
        --redeploy-latest            Rerun the latest successful user-triggered CodeDeploy deployment on each standalone instance before its AMI
        --replace-root-volume        Replace the root volume of the macos standalone instance with --ami or the newest AMI of its macOS version, then redeploy
        --update-packages            Upgrade the outdated Homebrew formulas of the macos standalone instance, redeploy and run its health check, restoring Homebrew when it fails
        --reset-instances            Recreate the standalone instances first; --instance is then optional
        --resize instance_type       Resize the standalone instances for the redeploy and AMI, then put them back
        --sequential_rollout
        --non-interactive            Never prompt: every question is answered no and the run stops
        --skip-lock                  Run alongside another deploy of the same profile and environment
        --skip-other-deploy-check    Do not look for signs of another deploy
        --skip-permission-check      Do not check the IAM permissions this run needs
        --skip-rollback              Leave a failed rollout as it is instead of rolling back to the previous AMIs
        --skip_scale_down
        --sms                        Send texts through the sms plugin for this run
        --spot_target_capacity spot_target_capacity
    -h, --help                       Print this help message
```

#### Examples deploy

```bash
# perform an ami of the betaX-api-standalone instance, create a launch config and update the auto scaling group
deploy.rb --profile in --environment beta --instance api

# create a launch configuration and update the auto scaling group (and spot fleet if existing) from the provided AMI id
deploy.rb --profile ugm --environment prod3 --instance worker --ami ami-09d6e0e85d7fba11d

# create the api and grpc AMIs in parallel, update the stack once, then roll both auto scaling groups in parallel
deploy.rb --profile ugm --environment rc --instance api,grpc

# same, but roll the auto scaling groups one after another to limit the extra capacity
deploy.rb --profile ugm --environment rc --instance api,grpc,worker --sequential_rollout

# use an existing api AMI, build the grpc one, then deploy both
deploy.rb --profile dev --environment rc --instance api,grpc --ami ami-09d6e0e85d7fba11d,none

# run every check and print the planned SSM changes without changing anything
deploy.rb --profile dev --environment rc --instance api,grpc --dry-run

# rerun the latest CodeDeploy deployment on a larger standalone instance, build the AMI, then restore the instance size
deploy.rb --profile dev --environment rc --instance api --redeploy-latest --resize m5.xlarge

# recreate the standalone instances without deploying
deploy.rb --profile dev --environment rc --reset-instances

# recreate the standalone instances, redeploy on them, then build and deploy their AMIs
deploy.rb --profile dev --environment rc --instance api,grpc --reset-instances --redeploy-latest

# install the pending updates on the standalone instances, redeploy and validate on the patched OS, then build and deploy their AMIs
deploy.rb --profile dev --environment rc --instance api,worker --patch-standalone --redeploy-latest

# move the macOS standalone instance to the newest EC2 macOS AMI of its version, then redeploy the worker application on it
deploy.rb --profile dev --environment beta2 --instance macos --replace-root-volume

# upgrade the outdated Homebrew formulas of the macOS standalone instance, restart the worker and check it, restoring Homebrew on failure
deploy.rb --profile dev --environment beta2 --instance macos --update-packages
```

Profiles can sign in with access keys or with AWS SSO. When an SSO session has expired, the run signs in again with `aws sso login --profile <profile>` if it has a terminal, and otherwise stops with that command.

Before changing anything, a run checks the profile's credentials and simulates the IAM permissions it needs, takes a lock per profile and environment, and looks for another deploy in progress. The lock is the SSM parameter `/deploy-rb/locks/<profile>/<environment>`, created only when it does not exist and deleted at the end, so local runs and runs in AWS (CodeBuild, CI) exclude each other; it holds who took it and when. A run that crashed leaves it behind: delete the parameter once no deploy is running. The deploy role needs `ssm:PutParameter`, `ssm:GetParameter` and `ssm:DeleteParameter` on it. For each running standalone instance it waits for the `UserDataCompleted` tag and checks the last lines of the CodeDeploy log over SSM. A stopped standalone instance skips those two checks. Without a terminal, or with `--non-interactive`, a question that needs an answer stops the run, except the wait for the tag, which waits.

`--dry-run` changes no AWS resource, AMI, SSM parameter, stack or auto scaling group. It still sends the read-only CodeDeploy log check to running standalone instances through SSM Run Command, so it needs `ssm:SendCommand` and leaves an entry in the SSM command history.

The deploy role needs `iam:SimulatePrincipalPolicy`, `codedeploy:ListDeployments`, `codedeploy:ListDeploymentInstances`, `ec2:DescribeSnapshots`, `ec2:DescribeTags`, `ssm:SendCommand` and `ssm:GetCommandInvocation`. AWS calls that are safe to repeat are retried through network problems and throttling. While AMIs are built, a status table shows each one's state, snapshot progress, AMI id and elapsed time. If only some AMIs fail, a terminal run asks whether to deploy the others. On failure or Ctrl-C, the run prints the command that deploys the AMIs already built. If the outcome of a stack update stays unknown because of a network failure, the SSM parameters keep their new values and the commands to restore them are printed.

`--redeploy-latest` reruns the newest successful user-triggered deployment of each instance's CodeDeploy group, waits for it and checks the CodeDeploy log before the AMI. The group must reach only that standalone instance. If it also reaches other instances, a terminal run asks whether to continue, remove the matching tags from them (this needs `ec2:DeleteTags`) or cancel, and a run without a terminal stops. A stopped standalone instance needs `--resize`, which starts it.

`--patch-standalone` installs the pending updates on each standalone instance with SSM Run Command before its redeploy and AMI: it waits for a running `apt-daily` or `apt-daily-upgrade` job, refreshes the package lists (waiting up to 10 minutes for the dpkg lock) and runs `unattended-upgrade`, the same security updates the standalone instances install every hour. When `/var/run/reboot-required` exists, it reboots the instance and waits, up to 30 minutes, for a new boot id with SSM online and the CodeDeploy agent running, so the AMI carries the new kernel. A failure stops that AMI before it is built, and the auto scaling group is not touched. Add `--redeploy-latest` so ValidateService checks the application on the patched OS. It needs a running instance (or `--resize`), `ec2:RebootInstances` and `ssm:DescribeInstanceInformation`. On success, `deploy_succeeded` lists each patched instance's package changes since the auto scaling group's previous AMI was created (`packages`: `name`, `from`, `to`, read from `/var/log/dpkg.log*` over SSM), which includes what `unattended-upgrades` installed before the run; when they cannot be read, it carries `packages_error` instead and the deploy still succeeds.

`--replace-root-volume` moves the `macos-<environment>-standalone` instance to a new EC2 macOS AMI without stopping it, so it keeps its dedicated host and skips the host scrubbing a stop and start would need. It takes `--ami`, or the newest Amazon `amzn-ec2-macos-<major>.*` AMI of the macOS version the instance runs (read from SSM, or from the name of its current AMI when SSM does not report it), and does nothing when the instance already runs it. The AMI on the root volume is the one recorded in the instance's `deploy-rb:root-image` tag after the last successful replacement, else its launch AMI. Before any change it takes the lock, looks for other deploys and checks that the `worker` CodeDeploy group reaches only the Mac, like `--redeploy-latest`. When the Mac has an executable `/usr/local/libexec/deploy-rb-preflight`, it runs it as root over SSM (also in a dry run) and stops before any change if it fails, so an application can check that a new volume would deploy, for example that its environment file can be generated. The script must be owned by root and writable by root only; it is installed on the instance, never taken from a tag, so tagging the instance cannot run commands on it. It then creates a root volume replacement task that keeps the old volume, waits for SSM and for a `UserDataCompleted` tag newer than the replacement (the bootstrap reruns on the new volume), and reruns the latest successful `worker` deployment. Every minute it also asks the Mac over SSM whether `ec2-macos-init` has finished; if it has and the tag is still old, the bootstrap failed and the run rolls back at once instead of waiting out the two hours, quoting the error lines of `/var/log/amazon/ec2/ec2-macos-init.log`. On success it tags the instance with `deploy-rb:root-image` and deletes the old volume. If anything fails after the swap, it puts the old volume back as the root volume, deleting the new one, waits for an SSM ping sent after that replacement finished, tags the instance with the AMI of that volume in `deploy-rb:root-image` (EC2 keeps reporting the failed AMI as its image), and exits 2; if that fails too, it exits 3. `--skip-rollback` leaves the new volume and keeps the old one. The instance keeps the launch AMI in its stack, so stack updates do not replace it. It needs `ec2:CreateReplaceRootVolumeTask`, `ec2:DescribeReplaceRootVolumeTasks`, `ec2:DeleteVolume`, `ec2:CreateTags`, `ssm:DescribeInstanceInformation`, `ssm:SendCommand` and `ssm:GetCommandInvocation`, and cannot be combined with the AMI build options.

`--update-packages` keeps the Homebrew formulas of the running `macos-<environment>-standalone` instance up to date, the macOS counterpart of `--patch-standalone`. Over SSM Run Command it runs `brew update` and `brew outdated --formula --verbose` as `ec2-user`, the owner of `/opt/homebrew`, and stops with nothing to do when no formula is outdated; pinned formulas (`brew pin`) are left out. Otherwise it takes the lock, looks for other deploys, checks that the `worker` CodeDeploy group reaches only the Mac and finds its latest successful deployment, runs `/usr/local/libexec/deploy-rb-preflight` when the Mac has one (so an application can check, before anything changes, that what its restart needs is reachable), and checks that the Mac has a root-owned, executable `/usr/local/libexec/deploy-rb-healthcheck`, stopping before any change without it. It then clones `/opt/homebrew` to `/opt/homebrew.deploy-rb` (an APFS clone with `cp -c`: about two minutes for 13 GB, and no extra space until files change), runs `brew upgrade --formula` (pinned formulas and their dependents are skipped), pins every formula that is not pinned yet (listed in `/var/db/deploy-rb.frozen-formulas`) so that an application cannot upgrade Homebrew again while it restarts (a `worker` bundle built with `#update-packages` carries a marker that runs `brew upgrade` on every deployment), reboots the Mac so launchd starts the application on the new binaries (macOS keeps blocking a replaced binary, such as PHP, from the instance metadata service until a reboot), reruns the latest `worker` deployment so the application restarts on the new formulas, runs the health check script as root up to 20 times, 30 seconds apart, while the application starts, and unpins the formulas it pinned, even when a step failed. On success it deletes the clone and reports each upgraded formula with its installed and new version (`name`, `from`, `to`) in `deploy_succeeded`. If the upgrade, the redeploy or the health check fails, it moves the clone back to `/opt/homebrew` (the whole prefix, so `etc/php` and the PECL extensions under `lib/php` are restored too), pins the restored formulas, reboots, reruns the deployment and the health check, and exits 2; if that fails too, it exits 3. `--skip-rollback` keeps the upgraded formulas and the clone. A dry run lists the outdated formulas (after `brew update`) and runs the checks without changing anything else. It needs `ec2:DescribeInstances`, `ec2:RebootInstances`, `ssm:DescribeInstanceInformation`, `ssm:SendCommand`, `ssm:GetCommandInvocation` and the `--redeploy-latest` permissions, and cannot be combined with the AMI build options or `--replace-root-volume`.

`--resize` stops each standalone instance, changes its type and starts it for the redeploy and AMI. It then restores the original type and power state, also after a failure, Ctrl-C or SIGTERM. If the restore fails, the run prints the commands to do it by hand. `--type` is unrelated: it still sets the auto scaling group instance type.

`--reset-instances` sets `InstanceEnabled` and, when the stack has worker instances, `WorkerInstanceEnabled` to 0, updates the stack, sets them to 1 and updates it again, waiting for each update. A failed update restores the SSM values from before it, so a failure in the second update leaves the instances disabled, and rerunning the option recovers them. With `--instance`, it needs `--redeploy-latest` or an `--ami` for every instance, because the new instances are blank.

The log marker defaults to `Validate service end.` and can be changed in `~/.deploy/config.yaml`; `false` only requires the log to exist:

```yaml
codedeploy:
  log_marker: Validate service end.
profiles:
  my-profile:
    codedeploy:
      worker:
        log_marker: Application start end.
```

After the stack update, only auto scaling groups with instances still on a previous AMI are scaled up and back down. The group's earlier capacity is kept in its `deploy-rb:rollout-baseline` tag, so rerunning the deploy finishes the rollout from that capacity, and the on-demand setting comes from the SSM parameters. Before the scale-up, the run suspends the group's `AlarmNotification` and `AZRebalance` processes, so a scaling alarm cannot remove servers during the rollout or its rollback. It records what it suspended in the `deploy-rb:suspended-processes` tag and resumes only those, after the rollout or the rollback; a process suspended by someone else stays suspended. An interrupted run, a failed rollback, or a failed scale-up with `--skip-rollback` leaves them suspended and prints the commands to resume them; a rerun resumes them too.

Nothing is scaled down until as many servers as the group keeps (at least one) are in service on the new AMI, and healthy behind a load balancer. After the scale-down, a warning lists any instance still on a previous AMI; if no instance is on the new one, the rollout fails. The deploy role needs `autoscaling:CreateOrUpdateTags`, `autoscaling:DeleteTags`, `autoscaling:SuspendProcesses` and `autoscaling:ResumeProcesses`.

When the rollout fails after the stack update (new instances that never become healthy, a timeout, a failing instance health check or health-check URL), the run rolls back on its own:

1. It puts the previous SSM values back and updates the stack, so the launch templates use the previous AMIs again
2. In each group, it adds replacements only when too few instances on the previous AMI are left, waits until the group has its earlier number of in-service instances (healthy targets behind a load balancer) that are not on the failed AMI, then terminates the failed instances one by one, lowering the capacity with each. It never lowers the capacity first: the `OldestLaunchTemplate` termination policy would end the healthy old instances and keep the failed ones
3. It waits for any extra instance still starting, then puts the earlier capacity and on-demand setting back, clears the rollout tag and resumes autoscaling

The rollback needs `autoscaling:TerminateInstanceInAutoScalingGroup`. Ctrl-C or SIGTERM does not roll back. `--skip-rollback` keeps the earlier behaviour: a failed scale-up leaves the group scaled up and prints the commands to scale it down by hand, and a failure after the scale-up restores the capacity.

After a deploy, the URLs in `~/.deploy/config.yaml` are checked with `curl`, which must be installed, so HTTP/2 endpoints work. A URL that does not answer 2xx is retried; a URL that keeps failing rolls the deploy back, or only gives a warning with `--skip-rollback`. An exact environment key wins over its family (`rc2`, then `rc`). Groups without a load balancer, such as the workers, are only `InService` without an instance health check: a shell command run with SSM Run Command on each new instance after the warm-up, retried with the same `healthcheck_retries` until it exits 0 (it needs `ssm:SendCommand` and `ssm:GetCommandInvocation`):

```yaml
healthcheck_retries:
  interval: 15
  give_up_after: 300
profiles:
  my-profile:
    healthchecks:
      rc:
        - https://rc.example.com/health
    instance_healthchecks:
      worker: systemctl is-active --quiet my-worker
```

A run exits with:

| Code | Meaning |
| --- | --- |
| `0` | Deployed |
| `1` | Stopped or failed before the stack update: production is unchanged |
| `2` | The rollout failed and was rolled back to the previous AMIs |
| `3` | Needs a human: the rollback failed, the stack update outcome is unknown, or `--skip-rollback` left a failed rollout as it is |

##### Notifications and run log

Each run writes a timestamped log to `~/.deploy/logs`, readable only by you. If that fails, the deploy continues without it. `--dry-run` writes no log and sends no notification. In `~/.deploy/config.yaml`, `log.directory` moves the logs and `log.enabled: false` turns them off.

Copy `plugins/plugins.sample.yaml` (under `libexec` in a Homebrew install) to `~/.deploy/plugins.yaml` and run `chmod 600` on it, because it can hold Twilio credentials and webhook tokens. Plugins stay off if the file belongs to someone else or others can access it. Nothing in `~/.deploy` is required.

| Plugin | Sends | Needs |
| --- | --- | --- |
| `voice` | Spoken progress | macOS |
| `macos_notification` | Alerts and notifications | macOS |
| `sms` | Outcomes and pending questions through Twilio | Twilio account, plus `--sms` or `always: true` |
| `webhook` | Events as JSON or a Slack message | An HTTP(S) URL |
| `sns` | Failures (`deploy_failed`, `deploy_aborted`, `deploy_interrupted`, `healthcheck_gave_up`, `rollback_failed`) to an SNS topic, such as the environment's notifications topic | `topic_arn`, and `sns:Publish` on it |

`deploy_succeeded` names each deployed instance's previous and new AMI (`amis`: `instance`, `from`, `to`). A plugin that fails to load or send only prints a warning. Each plugin accepts an `events` list. Health-check URLs are sent without their credentials or query string.

With several instances, every lookup runs before any AMI is created, an AMI failure stops the run before SSM or the stack is touched, and a failed rollout does not interrupt the others; once they finish, every group of the stack is rolled back. `--type` only applies to a single instance. Log lines are tagged with the instance name, e.g. `[grpc]`.

### encrypt-logs

Encrypt CloudWatch log groups with KMS keys and set retention policies. The script maps KMS keys to environments (beta, rc, prod) based on key descriptions and log group names. An expired AWS SSO session is renewed with `aws sso login` when the script runs in a terminal.

#### Usage encrypt-logs

```bash
Usage: encrypt-logs.rb options

options
        --profile profile
        --retention_in_days retention_in_days
    -h, --help                       Print this help message
```

#### Examples encrypt-logs

```bash
encrypt-logs.rb --profile myprofile --retention_in_days 90
```

### linters

Detect file types and run the appropriate linter. The linters are installed if not available on the system. The script runs every applicable linter, prints `Some checks failed.` and exits with status 1 if any of them reported an error.

When a `config/brakeman.yml` is present (`github-build` writes one for Rails apps), the Rails app is scanned with `brakeman --no-pager --exit-on-warn --exit-on-error --quiet .`, the same command CI runs.

When a `.shellcheckrc` is present, shell scripts are checked with `shellcheck` and then with built-in rules that shellcheck does not cover:

* **SL0001** - prefer `${var}` over `$var`.
* **SL0002** - prefer `==` over a single `=` inside `[ ... ]`.

These rules ignore single-quoted spans, escaped `\$` and comments, and a `# shellcheck disable=all` directive skips the rest of the file.

#### Examples linters

```bash
Checking GitHub Actions workflow files...
Checking Markdown...
Checking YAML...
Checking Ruby...
Inspecting 2 files
..

2 files inspected, no offenses detected

All checks passed.
```

### ssm-jump

Open an SSM connection to an EC2 instance, which can be specified by either:

* an EC2 internal IP address
* an EC2 instance ID
* an EC2 instance name (defined by the `Name` tag) (if multiple instances matches that name, the first one in the list will be chosen if `--autoselect-first` is set)

A VPN connection is not required. You need a matching AWS CLI profile, with access keys or AWS SSO, to retrieve information from EC2. When the session of an SSO profile has expired, `ssm-jump` runs `aws sso login` first.

#### Usage ssm-jump

```bash
Usage: ssm-jump [options] internal-ip|instance-id|instance-name
Options:
  -h, --help                                   Print this help message
  -p, --profile <profile>                      Specify the aws cli profile to use
  -a, --autoselect-first                       Automatically select first matching instance without prompting
  -f, --forward <host:remote_port:local_port>  Create a TCP tunnel to a host inside the VPC
  -c, --proxy-command <remote_port>            Establish an SSH session to be used as ProxyCommand
  -d, --document <ssm-document-name>           AWS Systems Manager document name (default: AWS-StartPortForwardingSessionToRemoteHost)
```

#### Examples ssm-jump

```bash
ssm-jump --profile ugm worker-prod3-spot
1     i-0123456789abcdef0    10.0.0.1        worker-prod3-spot
2     i-0123456789abcdef1    10.0.0.2        worker-prod3-spot
3     i-0123456789abcdef2    10.0.0.3        worker-prod3-spot
4     i-0123456789abcdef3    10.0.0.4        worker-prod3-spot
5     i-0123456789abcdef4    10.0.0.5        worker-prod3-spot
6     i-0123456789abcdef5    10.0.0.6        worker-prod3-spot
7     i-0123456789abcdef6    10.0.0.7        worker-prod3-spot
8     i-0123456789abcdef7    10.0.0.8        worker-prod3-spot
9     i-0123456789abcdef8    10.0.0.9        worker-prod3-spot
Connect to what line ?
```

```bash
ssm-jump --profile ugm worker-prod3-standalone --forward "db.example.com:6033:6033"
```

##### Use as an SSH ProxyCommand

The following snippet is a example of what could be added to your `~/.ssh/config`, which will let you use `ssh 10.1.x.x`, `ssh i-abcd1234`, or `ssh api-beta1-standalone`:

```ssh-config
Host 10.1.* 10.5.* 10.3.* i-* api-* grpc-* worker-*
    User                  ubuntu
    StrictHostKeyChecking no
    UserKnownHostsFile    /dev/null
    ProxyCommand          ssm-jump --profile myprofile --autoselect-first --proxy-command %p %h
```

You could also combine with subshells to manipulate the target name, for example if you want to have a specific prefix:

```ssh-config
Host myclient-api-* myclient-i-*
    User                  ubuntu
    StrictHostKeyChecking no
    UserKnownHostsFile    /dev/null
    ProxyCommand          ssm-jump --profile myprofile --autoselect-first --proxy-command %p $(echo "%h" | sed -E 's/^myclient-//')
```

That way, using `ssh myclient-api-rc5-standalone` will strip the `myclient-` prefix before trying to match an EC2 instance with that name.

##### Copy files to an instance (scp / rsync)

Once the `ProxyCommand` entry is in place, `scp` and `rsync` work through the same tunnel, so no VPN or public IP is needed:

```bash
scp ./build.zip worker-prod3-standalone:~/
rsync -avz --progress ./dist/ worker-prod3-standalone:~/dist/
```

Without an `~/.ssh/config` entry, pass the proxy inline:

```bash
scp -i ~/.ssh/mykey.pem \
    -o 'ProxyCommand=ssm-jump --profile myprofile --autoselect-first --proxy-command 22 worker-prod3-standalone' \
    ./build.zip ubuntu@worker-prod3-standalone:~/
```

##### EC2 Mac instances

EC2 Mac (`mac1.metal`, `mac2.metal`, `mac2-m2.metal`, ...) instances are reachable the same way, but the default user is `ec2-user` instead of `ubuntu`. Give them their own block so aliases like `ssh macos-beta2` or `scp file.zip macos-prod4:~/` map onto the `macos-<env>-standalone` instance name:

```ssh-config
Host macos-*
    User                  ec2-user
    IdentityFile          ~/.ssh/mykey.pem
    IdentitiesOnly        yes
    StrictHostKeyChecking no
    UserKnownHostsFile    /dev/null
    ProxyCommand          ssm-jump --profile myprofile --autoselect-first --proxy-command %p %h-standalone
```

Note: the SSM agent on macOS AMIs takes a few minutes to come up after boot, so a fresh Mac instance may reject the first connection attempts.

#### Windows Installation

`ssm-jump.install.bat` installs what `ssm-jump` and the `query-db` Claude Code skill need on a Windows machine, and configures nothing. With `winget`, it installs the AWS CLI, the Session Manager plugin, Git for Windows, jq and MySQL (for the `mysql` client). It saves `ssm-jump` as `%USERPROFILE%\bin\ssm-jump`, writes a `ssm-jump.cmd` wrapper next to it, and adds that folder and the MySQL `bin` folder to the user `PATH`. `ssm-jump` is a bash script, so Git for Windows is required even when the user only works in PowerShell 7: the wrapper runs the script through Git Bash, so the same `ssm-jump ...` command works in PowerShell, cmd and Git Bash, whichever shell Claude Code uses.

The administrator, before sending the script:

1. Grants `ec2:DescribeInstances`, and `ssm:StartSession` on the instance and the SSM document the user needs
2. Sends `ssm-jump.install.bat` (using Slack, email, etc.) with the region, the profile name and the exact `ssm-jump` command for each database, including `--document` when it is not the default `AWS-StartPortForwardingSessionToRemoteHost`

The user:

1. Creates their own AWS access key and secret key in the AWS console (IAM, Security credentials), so the secret key never leaves their machine
2. Double-clicks `ssm-jump.install.bat` (or runs it from PowerShell) and approves the Windows administrator prompts
3. Closes and reopens every terminal and Claude Code so the new `PATH` applies
4. Configures the AWS profile in PowerShell with `aws configure --profile myprofile`, entering the access key ID, secret access key and region, and pressing Enter for the output format
5. Checks it with `aws --profile myprofile sts get-caller-identity`

Then the user sets the variables `query-db` reads as Windows user environment variables (Start menu, "Edit environment variables for your account"), so Claude Code and its MCP servers see them however they are started. Example for one environment, `rc`, reaching MySQL through a tunnel on local port 6033 with a non-default SSM document:

| Variable          | Value                                                                                                                                      |
|-------------------|--------------------------------------------------------------------------------------------------------------------------------------------|
| `DB_ENVS`         | `rc`                                                                                                                                       |
| `MYSQL_HOST`      | `127.0.0.1`                                                                                                                                |
| `MYSQL_PORT_RC`   | `6033`                                                                                                                                     |
| `MYSQL_USER`      | database user                                                                                                                              |
| `MYSQL_PASS`      | database password                                                                                                                          |
| `MYSQL_DB`        | database name                                                                                                                              |
| `MYSQL_TUNNEL_RC` | `ssm-jump --profile myprofile --document MyPortForwardingDocument --autoselect-first api-rc-standalone --forward db.example.com:6033:6033` |

In the tunnel command:

* `--profile` is the profile the script set up
* `--document` is the SSM document the administrator named; leave it out only for the default document
* `--autoselect-first` is required, because `query-db` runs the command in the background and cannot answer the instance selection prompt
* The last number of `--forward` must equal `MYSQL_PORT_<ENV>`

Add one `<ENV>` to `DB_ENVS` per environment, each with its own `MYSQL_PORT_<ENV>`, `MYSQL_TUNNEL_<ENV>` and local port. To use a desktop database client instead, run the same tunnel command in Git Bash, leave it open, and connect to `127.0.0.1` on the local port.

### sync-jira-release

Synchronize Jira releases with GitHub pull requests. This tool automatically identifies all Jira issues mentioned in pull requests between two git tags and updates them with the specified Jira release version.

#### Usage sync-jira-release

```bash
sync-jira-release <tag1> <tag2> <jira_release>

Arguments:
  tag1          Git tag marking the start of the release range (older tag)
  tag2          Git tag marking the end of the release range (newer tag)
  jira_release  Name of the Jira release to associate with the issues

Required environment variables:
  JIRA_USER_EMAIL  Email address of the Jira user account
  JIRA_API_TOKEN   API token for Jira authentication
  JIRA_BASE_URL    Base URL of your Jira instance (e.g., https://company.atlassian.net)
  GITHUB_TOKEN     GitHub personal access token for authentication
```

Prerequisites:

* Both git tags must exist in the repository
* The Jira release must already exist in Jira
* Repository must have a pull request template containing the Jira project key pattern (e.g., `[DEV-XXXX]`) — `pull_request_template.md` or `PULL_REQUEST_TEMPLATE.md`, in `.github/` or at the repository root
* Pull request descriptions should contain Jira issue keys in the format `PROJECT-NUMBER`

The tool will:

1. Auto-install the Jira CLI if not present (macOS/Linux, arm64 and x86_64)
2. Extract the Jira project key from your PR template
3. Find all pull requests between the two tags
4. Extract Jira issue keys from PR descriptions
5. Update each issue to add the release fix version
6. Print the link to the Jira release report

#### Examples sync-jira-release

```bash
# Set up environment variables
export JIRA_USER_EMAIL="developer@company.com"
export JIRA_API_TOKEN="your_api_token_here"
export JIRA_BASE_URL="https://company.atlassian.net"
export GITHUB_TOKEN="your_github_token"

# Sync issues from all PRs between v1.0.0 and v1.1.0 to Jira release "Release 1.1.0"
sync-jira-release v1.0.0 v1.1.0 "Release 1.1.0"

# Sync issues from all PRs between two recent tags
sync-jira-release v2023.10.01 v2023.11.01 "November 2023 Release"
```

### brew-resources

Generate Homebrew formula `resource` blocks from a `Gemfile.lock`. For every runtime gem — the default-group dependencies declared in the `Gemfile` and everything they pull in, excluding development-group gems and `bundler` — it downloads the gem from rubygems.org, computes its SHA256, and prints the matching `resource` stanza — wrapping platform-specific gems in `on_macos`/`on_linux` and `on_intel`/`on_arm` blocks. Run it from a directory containing both a `Gemfile` and its `Gemfile.lock`.

When the lockfile holds both a source gem and platform gems of the same name, only one kind is printed: the platform gems when they cover macOS and Linux on Intel and ARM and all support the target Ruby, otherwise the source gem. Windows, Java and musl gems are ignored. The command fails when no such choice supports that Ruby. The target is the Ruby running the script unless `--ruby-version` names another.

#### Examples brew-resources

```bash
# Print resource blocks for the current Gemfile.lock
brew-resources.rb

# Capture them to paste into a Homebrew formula
brew-resources.rb > resources.rb

# Select gems for a formula that depends on ruby@4.1
brew-resources.rb --ruby-version 4.1
```

## Contributing

We love your input! We want to make contributing to this project as easy and transparent as possible, whether it's:

* Reporting a bug
* Discussing the current state of the code
* Submitting a fix
* Proposing new features
* Becoming a maintainer

Pull requests are the best way to propose changes to the codebase. We actively welcome your pull requests:

1. Fork the repo and create your branch from `master`.
2. If you've added code that should be tested, add tests. Ensure the test suite passes.
3. Update the documentation.
4. Make sure your code lints.
5. Issue that pull request!

When you submit code changes, your submissions are understood to be under the same [License](LICENSE) that covers the
project. Feel free to contact the maintainers if that's a concern.
