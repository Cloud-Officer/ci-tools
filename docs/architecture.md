# Architecture Design

## Table of Contents

- [Architecture diagram](#architecture-diagram)
- [Software units](#software-units)
- [Software of Unknown Provenance](#software-of-unknown-provenance)
- [Critical algorithms](#critical-algorithms)
- [Risk controls](#risk-controls)

## Architecture diagram

```text
┌─────────────────────────────────────────────────────────────────────────────┐
│                              CI-TOOLS                                       │
│                    Collection of DevOps Automation Tools                    │
├─────────────────────────────────────────────────────────────────────────────┤
│                                                                             │
│  ┌─────────────────────────────────────────────────────────────────────┐   │
│  │                     Ruby Scripts (AWS SDK)                          │   │
│  │  ┌───────────┐  ┌────────────┐  ┌─────────────┐  ┌───────────────┐  │   │
│  │  │ deploy.rb │  │ cycle-keys │  │encrypt-logs │  │brew-resources │  │   │
│  │  │           │  │    .rb     │  │    .rb      │  │     .rb       │  │   │
│  │  └─────┬─────┘  └─────┬──────┘  └──────┬──────┘  └───────┬───────┘  │   │
│  │        │              │                │                 │          │   │
│  │        └──────────────┴────────────────┴─────────────────┘          │   │
│  │                              ├──────────────────────┐               │   │
│  │                              │                      │               │   │
│  │                     ┌────────▼────────┐    ┌────────▼──────────┐    │   │
│  │                     │   AWS SDK Ruby  │    │  lib/cli_main.rb  │    │   │
│  │                     │  (EC2, ASG, CF, │    │     (CliMain)     │    │   │
│  │                     │  IAM, KMS, SSM, │    │  shared errors +  │    │   │
│  │                     │ Lambda, ELB,CW) │    │  option parsing   │    │   │
│  │                     └────────┬────────┘    └───────────────────┘    │   │
│  └──────────────────────────────┼──────────────────────────────────────┘   │
│                                 │                                          │
│  ┌──────────────────────────────┼──────────────────────────────────────┐   │
│  │                     Bash Scripts                                    │   │
│  │  ┌───────────┐  ┌────────────┐  ┌──────────────────┐  ┌──────────┐  │   │
│  │  │  linters  │  │  ssm-jump  │  │sync-jira-release │  │ generate │  │   │
│  │  │           │  │            │  │                  │  │codeowners│  │   │
│  │  └─────┬─────┘  └─────┬──────┘  └────────┬─────────┘  └────┬─────┘  │   │
│  │        │              │                  │                 │        │   │
│  │        ▼              ▼                  ▼                 ▼        │   │
│  │  ┌──────────┐  ┌───────────┐      ┌──────────┐       ┌──────────┐   │   │
│  │  │ External │  │  AWS CLI  │      │ gh CLI + │       │   Bash   │   │
│  │  │ Linters  │  │  + SSM    │      │ jira CLI │       │  Utils   │   │
│  │  └──────────┘  └───────────┘      └──────────┘       └──────────┘   │   │
│  └─────────────────────────────────────────────────────────────────────┘   │
│                                                                             │
│  ┌─────────────────────────────────────────────────────────────────────┐   │
│  │                     Windows Installer                               │   │
│  │  ┌──────────────────────┐                                           │   │
│  │  │ ssm-jump.install.bat │  winget: AWS CLI, SSM plugin, Git bash,   │   │
│  │  └──────────────────────┘  jq, MySQL client, ssm-jump on PATH       │   │
│  └─────────────────────────────────────────────────────────────────────┘   │
│                                                                             │
│  ┌─────────────────────────────────────────────────────────────────────┐   │
│  │                     Quality Gates                                   │   │
│  │  ┌───────────────┐  ┌───────────────┐  ┌───────────────────────┐    │   │
│  │  │ spec/ (RSpec) │  │ tests/ (Bats) │  │  .github/workflows/   │    │   │
│  │  │ Ruby unit spec│  │ shell + Docker│  │ build, docker, approve│    │   │
│  │  └───────────────┘  └───────────────┘  └───────────────────────┘    │   │
│  └─────────────────────────────────────────────────────────────────────┘   │
│                                                                             │
│  ┌─────────────────────────────────────────────────────────────────────┐   │
│  │                     Distribution Methods                            │   │
│  │  ┌───────────────┐  ┌───────────────┐  ┌───────────────────────┐    │   │
│  │  │    Docker     │  │   Homebrew    │  │   Direct Execution    │    │   │
│  │  │   Container   │  │    Formula    │  │   (bundle install)    │    │   │
│  │  └───────────────┘  └───────────────┘  └───────────────────────┘    │   │
│  └─────────────────────────────────────────────────────────────────────┘   │
│                                                                             │
└─────────────────────────────────────────────────────────────────────────────┘
                                    │
                                    ▼
┌─────────────────────────────────────────────────────────────────────────────┐
│                           AWS Services                                      │
│  ┌─────────┐ ┌─────────┐ ┌─────────┐ ┌─────────┐ ┌─────────┐ ┌─────────┐   │
│  │   EC2   │ │   ASG   │ │CloudForm│ │   IAM   │ │   SSM   │ │  Lambda │   │
│  └─────────┘ └─────────┘ └─────────┘ └─────────┘ └─────────┘ └─────────┘   │
│  ┌─────────┐ ┌─────────┐ ┌─────────┐ ┌─────────┐                           │
│  │   KMS   │ │CloudFrnt│ │   ELB   │ │CloudWtch│                           │
│  └─────────┘ └─────────┘ └─────────┘ └─────────┘                           │
└─────────────────────────────────────────────────────────────────────────────┘
```

### System Overview

CI-Tools is a collection of DevOps automation tools designed to run locally or within CI/CD pipelines. The toolkit provides utilities for AWS infrastructure deployment, security key management, code linting, and development workflow automation.

### Component Interactions

- **Ruby scripts** interact with AWS services through the official AWS SDK for Ruby
- **Ruby scripts** share `lib/cli_main.rb` (the `CliMain` module) for top-level error handling, line-flushed stdout (so a log piped to CloudWatch, as in the `deploy-runner` CodeBuild project, follows the run) and command-line option parsing
- **Bash scripts** utilize external CLI tools (AWS CLI, GitHub CLI, Jira CLI) for service integration
- **Linters script** orchestrates multiple language-specific linting tools, reading the rule sets and exclusions from the root configuration files (`.rubocop.yml`, `.hadolint.yaml`, `trivy.yaml`, `.semgrepignore`, and the rest)
- **Windows installer** (`ssm-jump.install.bat`) provisions the `ssm-jump` and `query-db` prerequisites with `winget` and puts `ssm-jump` on the user `PATH`
- **GitHub Actions workflows** lint, scan, and test every pull request, and publish the Docker image on tag pushes
- **Distribution** is supported via Docker containers, Homebrew formulas, or direct Ruby bundler installation

## Software units

### deploy.rb

**Purpose:** Automates AWS Auto Scaling Group (ASG), spot fleet, and Lambda deployments.

**Location:** `deploy.rb`

**Key Components:**

- `poll_until`: Shared polling helper that checks first, sleeps `POLL_INTERVAL` (15 s) between checks, and raises after `MAX_POLL_ATTEMPTS` (120) checks
- `wait_for_healthy_instances`: Polls ELB target group health status until all instances are healthy
- `wait_for_asg_instance_count`: Polls ASG until it reaches a target instance count. On scale-down, instances in a `TERMINATING_STATES` state count as gone
- `wait_for_stack_update`: Polls CloudFormation stack status until update completes or fails, printing every stack event that appeared since the previous poll
- `latest_stack_event_id` / `new_stack_events` / `log_stack_event`: Record the newest stack event before `update_stack`, then on each poll page through `describe_stack_events` back to the last event seen and log the new ones oldest first (logical resource, type, status, and status reason)
- `capture_ssm_snapshot` / `restore_ssm_parameters`: Snapshot and rollback SSM parameters around CloudFormation updates
- `fetch_no_echo_parameter_keys`: Reads the stack's own template summary and returns every parameter declared `NoEcho`, so the secret set is discovered rather than hand-maintained. A failed `get_template_summary` call aborts the deploy before any SSM or stack change
- `mark_cfn_secrets_for_previous_value!`: Flags those parameters, unioned with the `CFN_KNOWN_SECRET_PARAMETERS` backstop, plus any parameter whose value is the `****` mask, as `use_previous_value` so secrets are never re-sent to CloudFormation. `describe_stacks` reports a `NoEcho` value as `****`, and resending that string would overwrite the real secret with asterisks
- `create_ami` / `wait_for_image`: Create an AMI from the standalone instance, recover it by name if the response was lost, and poll its state and size-weighted snapshot progress
- `with_network_retries`: Retries repeatable AWS calls through network errors, throttling and 5xx responses until a deadline
- `AmiJob` / `AmiStatusTable`: Track each AMI build and show it as a live table, or as one line per change without a terminal
- `confirm_partial_ami_failure` / `with_resume_command`: Offer to deploy the AMIs that succeeded, and print the command that deploys built AMIs after a failure
- `deploy_each`: Runs one step for every instance named in `--instance` (comma-separated), in parallel threads with a `[name]` log tag when there are several, and raises after all finish if any failed
- `publish_lambda_and_update_cloudfront`: Publishes a Lambda version and repoints the matching CloudFront distribution's associations
- `check_credentials` / `check_permissions`: Stop on unusable credentials (an expired AWS SSO session is renewed through `AwsSso.with_sign_in` first), then simulate the IAM actions listed by `DeployPermissions.required` for the selected options
- `with_deploy_lock`: Holds the SSM parameter `/deploy-rb/locks/<profile>/<environment>` for the whole run. `put_parameter` without `overwrite` creates it only when no other run holds it, so local and cloud runs exclude each other; it is deleted at the end only while it still names this run, and a crashed run leaves it for a human to delete
- `check_for_other_deploys`: Stops when CodeDeploy is deploying to a standalone instance about to be imaged, and asks about other active deployments, pending AMIs and stacks in progress
- `check_standalones`: For running standalone instances, waits for the `UserDataCompleted` tag and verifies the CodeDeploy log marker through SSM Run Command
- `plan_instance_rollout` / `stale_instance_ids`: Compare each ASG instance's AMI with the new one, so only groups still on an old AMI are scaled
- `suspend_scaling` / `resume_scaling`: Suspend `AlarmNotification` and `AZRebalance` for the rollout and its rollback, record what was suspended in the `deploy-rb:suspended-processes` tag, and resume only that
- `wait_for_new_instances` / `check_stale_instances`: Before a scale-down, require enough ready instances on the new AMI; after it, warn about instances on a previous AMI and fail when none is on the new one
- `scale_up_for_rollout` / `print_scale_down_commands`: Scale up from the recorded baseline; with `--skip-rollback`, a failure leaves the group scaled up with manual commands
- `check_new_instances` / `run_instance_healthcheck`: After the warm-up, run the profile's `instance_healthchecks` command with SSM Run Command on the in-service instances on the new AMI, retried until it exits 0 or `healthcheck_retries.give_up_after`
- `with_rollout_rollback` / `roll_back_after` / `roll_back_deploy`: On any failure after the stack update, restore the SSM snapshot (failing on error), update the stack again, and roll every group back; the outcome raises `DeployErrors::RolledBack` or, when the rollback fails, `DeployErrors::NeedsHuman` (`lib/deploy_errors.rb`)
- `roll_back_instance` / `replace_failed_instances` / `wait_for_replacements`: Add replacements only when too few instances on the previous AMI are ready, wait for the earlier number of in-service (and, behind a load balancer, healthy) instances not on it, terminate the failed ones with `should_decrement_desired_capacity`, wait for any extra instance still starting (`wait_for_remaining_instances`), then restore the baseline capacity, on-demand setting and rollout tag, and resume autoscaling. Lowering the capacity first would let the `OldestLaunchTemplate` termination policy end the healthy old instances
- `update_stack_or_escalate`: Turns a stack update whose outcome a network failure left unknown into `DeployErrors::NeedsHuman`
- `run_healthchecks`: Retries the configured URLs with `curl` for a limited time; a URL that keeps failing raises (and rolls back) unless `--skip-rollback`, which only warns
- `interactive?`: False without a terminal or with `--non-interactive`, so every question fails closed
- `deploy_from_cli`: Exits 1 when a run stops before the stack update, 2 after a clean rollback and 3 when a human must look
- `Plugin` / `PluginManager` (`lib/plugin.rb`, `lib/plugin_manager.rb`, `plugins/`): Load the plugins enabled in `~/.deploy/plugins.yaml` and deliver events on one thread per plugin, so a failing plugin only warns
- `RunLog` / `TeeOutput`: Copy the run's output to an owner-only file under `~/.deploy/logs`
- `print_dry_run_plan`: Prints the AMIs and SSM changes a `--dry-run` would make
- `plan_standalone_chores`: Before any change, plans each AMI build's `--resize`, `--patch-standalone` and `--redeploy-latest` work and stops on a problem
- `patch_standalone` / `install_updates` / `reboot_standalone`: With `--patch-standalone`, after the resize and before the redeploy, run `PATCH_COMMANDS` through SSM Run Command (wait for the apt timers, refresh the lists, `unattended-upgrade`), and when the command exits `REBOOT_REQUIRED_CODE` because `/var/run/reboot-required` exists, reboot through EC2 and wait for a new `boot_id` with the CodeDeploy agent running (`READY_COMMANDS`), within `PATCH_TIMEOUT`
- `previous_amis` / `success_details` / `package_changes`: Before the rollout, read each instance's current `<ssm_prefix>/<Prefix>ImageId`; after it, send `deploy_succeeded` with `amis` (previous and new AMI) and, for `--patch-standalone`, `packages`: the `install`, `upgrade` and `remove` lines of `/var/log/dpkg.log*` since that AMI's creation, merged per package (`parse_package_changes`). A failure to read them is a warning (`packages_error`), never a failed deploy
- `replace_root_volume` / `swap_root_volume` / `roll_back_root_volume`: With `--replace-root-volume` on the `macos` instance, pick `--ami` or the newest Amazon AMI of the instance's macOS major version (`latest_macos_image`, version from SSM `PlatformVersion`, else the current AMI's name; current AMI from the `deploy-rb:root-image` tag, else the launch AMI), run the lock, other-deploy and `worker` group checks and the root-owned `/usr/local/libexec/deploy-rb-preflight` script when the Mac has one, over SSM (`run_root_volume_preflight`, `MACOS_PREFLIGHT_COMMANDS`, `PreflightError` when it fails), replace the root volume keeping the old one (`CreateReplaceRootVolumeTask`), wait for SSM and a new `UserDataCompleted` tag (`wait_for_bootstrap`, `MACOS_BOOTSTRAP_TIMEOUT`), failing at once when `ec2-macos-init` finished without it (`check_macos_init`, every `MACOS_INIT_CHECK_EVERY` polls), redeploy the latest `worker` deployment, record the AMI in the `deploy-rb:root-image` tag, then delete the old volume. A failure after the swap puts the old volume back, waits for an SSM ping newer than that replacement and records the AMI of the old volume in `deploy-rb:root-image`, since EC2 keeps reporting the failed AMI (`DeployErrors::RolledBack`, exit 2) or, when that fails, raises `DeployErrors::NeedsHuman` (exit 3)
- `update_packages` / `upgrade_and_check` / `roll_back_packages`: With `--update-packages` on the running `macos` instance, list the outdated unpinned Homebrew formulas as `ec2-user` over SSM (`outdated_formulas`, `MACOS_OUTDATED_COMMANDS`) and stop when there are none; run the lock, other-deploy and `worker` group checks, the optional preflight script, and require a root-owned `/usr/local/libexec/deploy-rb-healthcheck` (`check_package_healthcheck`, `PreflightError` without it); clone `/opt/homebrew` to `/opt/homebrew.deploy-rb` (`MACOS_BACKUP_COMMANDS`), `brew upgrade --formula`, then restart (`restart_and_check`): pin every unpinned formula (`MACOS_FREEZE_COMMANDS`, list in `MACOS_FROZEN_FORMULAS`) so the application cannot upgrade Homebrew while it restarts, reboot the Mac (`reboot_macos`: `kern.bootsessionuuid` before, `reboot_standalone` with `MACOS_READY_COMMANDS`), redeploy the latest `worker` deployment and run the health check until it passes (`wait_for_package_health`, `MACOS_HEALTHCHECK_ATTEMPTS` every `MACOS_HEALTHCHECK_INTERVAL` seconds), and unpin those formulas whatever happened (`thaw_formulas`, `MACOS_THAW_COMMANDS`, a failure only warns); then delete the clone and report each formula's installed and new version in `deploy_succeeded` (`parse_outdated_formula`). A failure moves the clone back and restarts the same way (pin, reboot, redeploy, health check) (`DeployErrors::RolledBack`, exit 2) or raises `DeployErrors::NeedsHuman` (exit 3) when that fails too
- `check_deployment_group_targets` / `find_redeployments`: Ensure a CodeDeploy group reaches only its standalone instance, then pick the newest successful user-triggered deployment
- `redeploy_and_check`: Waits for the environment's stacks, reruns the deployment without starting it twice, waits for it and checks the CodeDeploy log
- `resize_standalone` / `restore_standalone_size`: Change a standalone instance's type for the build, then restore its type and power state. `build_ami` defers `Interrupt` during the restore, so Ctrl-C and SIGTERM cannot cut it short
- `reset_standalone_instances`: Recreates the standalone instances through two waited stack updates, with SSM rollback
- Main deployment logic: Creates AMIs, updates CloudFormation stacks, manages ASG scaling

**Functionality:**

- Runs pre-flight checks before any AMI, SSM or stack change, each with a matching `--skip-*` option, and exits with one line when one fails
- Creates EC2 AMIs from standalone instances, in parallel when several instances are deployed
- Deploys several instances in one run with one SSM update and one CloudFormation stack update, then rolls the auto scaling groups out in parallel (or one at a time with `--sequential_rollout`)
- Updates CloudFormation stack parameters via SSM
- Streams CloudFormation stack events to the log while waiting for the stack update, so a failing resource and its reason are visible without opening the console
- Captures SSM parameter snapshots and restores them if the CloudFormation update fails. When a network failure leaves the outcome unknown, it keeps the new values and prints the restore commands
- Preserves existing values for secret CloudFormation parameters instead of transmitting them
- Rolls a failed rollout back to the previous AMIs on its own, replacing the failed instances before removing any, and reports the outcome through the exit code and the `rollback_*` plugin events. With `--skip-rollback`, restores the original desired capacity when a rolling deploy fails after the scale-up
- Manages ASG desired capacity with blue/green deployment pattern
- Restores ASG mixed-instances policy via an `ensure` block even if scaling fails
- Publishes Lambda versions and updates CloudFront distributions
- Supports spot instance deployments with mixed instance policies

**Internal Dependencies:** lib/ami_job.rb (AmiJob), lib/ami_status_table.rb (AmiStatusTable), lib/aws_sso.rb (AwsSso), lib/cli_main.rb (CliMain), lib/deploy_errors.rb (DeployErrors), lib/deploy_permissions.rb (DeployPermissions)

**External Dependencies:** aws-sdk-autoscaling, aws-sdk-cloudformation, aws-sdk-cloudfront, aws-sdk-codedeploy, aws-sdk-core, aws-sdk-ec2, aws-sdk-elasticloadbalancingv2, aws-sdk-iam, aws-sdk-lambda, aws-sdk-sns (the `sns` plugin), aws-sdk-ssm

### cycle-keys.rb

**Purpose:** Rotates AWS IAM access keys by creating new keys and safely removing old ones.

**Location:** `cycle-keys.rb`

**Key Components:**

- Credentials file parser using IniParse
- `credentials_file`: Resolves the credentials file like the AWS SDK does (`AWS_SHARED_CREDENTIALS_FILE`, else `~/.aws/credentials`); `run_cycle_keys` resolves it once and passes it down to `process_credential_profile`
- Key rotation logic with age-based thresholds
- `cleanup_secondary_keys`: Disables and deletes any non-primary keys before rotation
- `create_and_save_new_key`: Creates a new access key and persists it under an exclusive file lock
- `save_credentials`: Replaces the credentials file atomically: writes the rendered INI to a `0600` temp file in the same directory, fsyncs it, then renames it over the file (following a symlinked `~/.aws/credentials` to its target), so a failed write leaves the original file intact
- `new_key_usable?`: Polls IAM with the new key until it authenticates (`NEW_KEY_ACTIVATION_ATTEMPTS` × `NEW_KEY_ACTIVATION_DELAY_SECONDS`), absorbing IAM's eventual consistency before the old key is retired
- `with_new_key_retry`: Retries the old-key disable and delete when IAM still rejects the new key with `InvalidClientTokenId`, re-raising after the last attempt
- `with_credentials_lock`: Wraps the read, rotation, and save in a single exclusive lock on the sibling `<credentials file>.lock` file. `flock` is tied to the open file description, so the save paths must not re-open the lock file or they would deadlock against the lock already held
- Error context follows the `CliMain` convention throughout: failures are reported with `warn(e.full_message)` on STDERR, which renders one frame per line and walks `e.cause`, rather than `pp(e)`, which printed a single line to STDOUT and dropped both
- `disable_and_delete_old_key`: Disables and deletes the previous key with rollback on failure

**Functionality:**

- Reads AWS credentials from `AWS_SHARED_CREDENTIALS_FILE`, else `~/.aws/credentials`
- Reports an AWS SSO profile (absent from the credentials file, with `sso_session` or `sso_start_url` in `~/.aws/config`) as having no key to rotate and exits 0, through `report_missing_profile`
- Creates new access keys when current keys exceed 80 days (override with `--force`)
- Holds one exclusive `flock` on the sibling `<credentials file>.lock` across the whole read-modify-write cycle (`with_credentials_lock`), not just the save: locking only the write let two concurrent runs parse the same pre-rotation snapshot and the second write back a file whose other profiles the first had already rotated
- Retires the old key through a client built from the **new** key, so neither the delete nor the rollback is signed with the credentials being invalidated
- Rolls back (re-activates the original key, then deletes the new key and restores the original credentials) if disabling or deleting the old key fails
- Disables and deletes old keys after successful rotation
- Updates credentials file with new key material through an atomic temp-file-plus-rename (`save_credentials`), on rotation and on rollback

**Internal Dependencies:** lib/aws_sso.rb (AwsSso), lib/cli_main.rb (CliMain)

**External Dependencies:** aws-sdk-iam, date, iniparse, tempfile

### encrypt-logs.rb

**Purpose:** Encrypts CloudWatch log groups with KMS keys and sets retention policies.

**Location:** `encrypt-logs.rb`

**Key Components:**

- KMS key discovery by environment prefix
- Log group encryption and retention management

**Functionality:**

- Lists KMS keys and maps them to environments (beta, rc, prod)
- Iterates through CloudWatch log groups
- Associates KMS keys based on environment naming conventions
- Sets log retention policies
- Checks the profile with `sts:GetCallerIdentity` before any change, renewing an expired AWS SSO session through `AwsSso.with_sign_in`

**Internal Dependencies:** lib/aws_sso.rb (AwsSso), lib/cli_main.rb (CliMain)

**External Dependencies:** aws-sdk-cloudwatchlogs, aws-sdk-core, aws-sdk-kms

### linters

**Purpose:** Detects file types in a repository and runs appropriate linters with auto-installation.

**Location:** `linters`

**Key Components:**

- Bash 4+ bootstrap: the script uses `mapfile`, so it checks `BASH_VERSINFO` and re-execs under `/opt/homebrew/bin/bash`, `/usr/local/bin/bash`, or `/usr/bin/bash` when started by macOS's system Bash 3.2; it exits with an install hint if no Bash 4+ is found
- File type detection based on configuration files
- Linter installation for missing tools (`is_darwin` selects Homebrew vs. apt/go/npm/gem, `pipx_install` isolates Python tools such as cfn-lint and semgrep because Debian 12+/Ubuntu 23.04+ mark the system Python externally managed under PEP 668)
- Checksum-verified binary install for hadolint on Linux: the arch-appropriate release asset (`hadolint-linux-x86_64` / `hadolint-linux-arm64`, selected by `release_arch`) is downloaded to a temporary file, compared against its entry in the published `checksums.sha256`, and only then moved into `/usr/local/bin` with `sudo install -m 0755` (the container runs as the unprivileged `citools` user, so a direct write would fail)
- `release_arch`: Maps `uname -m` onto the architecture suffix used by release assets (`arm64` / `x86_64`), failing on anything else, so binary downloads never assume x86_64
- `find_shell_scripts`: Shell-script discovery for shellcheck and the custom SL rules — `*.sh` by name, plus extensionless executables whose shebang names a shell. The tools this repo ships install onto `PATH` without a suffix, so a name-only glob never saw them. Detection is by shebang, not the executable bit, because a non-shell script fails with `SC1071` rather than being skipped. The regex matches the one `github-build` uses to decide whether to enable ShellCheck for a repository (`config/linters.yaml` → `shellcheck.shebang_match`); the block itself stays gated on the `.shellcheckrc` that `github-build` emits
- Zero-match guards: `find_lintable` results are collected into an array and the linter is skipped when it is empty — invoking `shellcheck` or `hadolint` with no file operands exits non-zero on a usage dump and would otherwise fail the build for a tree that simply has nothing to lint
- `find_lintable`: Shared `find` filter that excludes 26 dependency and build-output directories (including `.claude/worktrees`), mirroring the 26 entries of the `ghb:excluded-dirs` blocks `github-build` generates from `config/languages.yaml` into `trivy.yaml`, `.semgrepignore`, `.yamllint.yml`, and `.markdownlint-cli2.yaml` (as glob negations). This list is kept in step with those blocks by hand, and a directory present in the generated blocks but missing here means it gets linted
- `brew_or_apt_install`, `brew_or_go_install`, `npm_install`, `gem_install`: Install helpers backing the per-tool blocks, so each tool declares only what differs (command name, apt package override, Go module path, Homebrew tap) rather than repeating the platform branch
- `sudo_for_user_command`: Emits `sudo` or an empty string depending on whether the target tool's install prefix is user-writable
- Multi-linter execution with failure tracking: every linter runs even after an earlier one fails, and `FAILED` is checked once at the end
- Built-in custom shell-script rules (`shell_lint_custom`) that run after shellcheck

**Supported Linters:**

- actionlint: GitHub Actions workflows
- markdownlint-cli2: Markdown files
- yamllint: YAML files
- shellcheck: Shell scripts
- hadolint: Dockerfiles
- cfn-lint: CloudFormation templates
- golangci-lint: Go code
- pmd: Java/JS/SQL (Homebrew on macOS; signature-verified distribution zip into `/opt` on Linux)
- eslint: JavaScript
- ktlint: Kotlin
- bandit: Python security
- flake8: Python style, with the flake8-docstrings plugin CI installs (added to the flake8 environment when missing)
- protolint: Protocol Buffers
- rubocop: Ruby code
- brakeman: Rails security scanning (runs when `config/brakeman.yml`, written by `github-build` for Rails apps, is present; installed with `gem install brakeman --no-document`)
- semgrep: Security scanning
- trivy: Vulnerability, secret, and misconfiguration scanning
- swiftlint: Swift code

**Built-in Shell Rules:**

Beyond shellcheck, the script applies custom shell-script rules (`shell_lint_custom`) over the same file set `find_shell_scripts` hands to shellcheck — `*.sh` by name plus extensionless executables with a shell shebang:

- SL0001: prefer `${var}` over `$var` for variable references
- SL0002: prefer `==` over a single `=` for string comparison inside `[ ... ]`

Single-quoted spans, escaped `\$`, and comments are ignored; a `# shellcheck disable=all` directive skips the rest of that file.

**Internal Dependencies:** None

**External Dependencies:** Bash 4 or newer, plus various external linting tools (auto-installed via Homebrew, apt, pipx, npm, gem, or `go install`)

### ssm-jump

**Purpose:** Opens AWS Systems Manager Session Manager connections to EC2 instances.

**Location:** `ssm-jump`

**Key Components:**

- Instance lookup by IP, instance ID, or Name tag
- Port forwarding and SSH proxy support
- Configurable SSM document name (`--document`, default `AWS-StartPortForwardingSessionToRemoteHost`)
- Non-interactive match selection via `--autoselect-first`, which takes the first matching instance instead of prompting

**Functionality:**

- Runs `aws sso login` before the lookup when the profile is an AWS SSO profile whose session has expired; access-key profiles are untouched
- Resolves EC2 instances by private IP, instance ID, or Name tag
- Supports TCP tunneling via port forwarding (`--forward host:remote_port:local_port`)
- Can be used as SSH ProxyCommand for seamless SSH integration (switches to `AWS-StartSSHSession`)
- Builds the SSM `--parameters` payload with `jq` to prevent JSON injection
- Interactive instance selection when multiple matches found; a closed stdin at that prompt is reported as an error naming `--autoselect-first` rather than terminating the script silently
- Every value-taking option is guarded by `require_value`, so a flag given without its value is reported through the script's own `fatal` instead of aborting on bash's `unbound variable` under `set -u`

**Internal Dependencies:** None

**External Dependencies:** AWS CLI, jq

### ssm-jump.install.bat

**Purpose:** Windows installer that provisions the prerequisites for `ssm-jump` and the `query-db` Claude Code skill.

**Location:** `ssm-jump.install.bat`

**Key Components:**

- Prerequisite installation via `winget`
- User `PATH` update through PowerShell

**Functionality:**

- Installs the AWS CLI, Session Manager plugin, Git for Windows, jq and MySQL (for the `mysql` client) using `winget`, and verifies each one is present
- Downloads the `ssm-jump` script from GitHub to `%USERPROFILE%\bin\ssm-jump`, writes a `ssm-jump.cmd` wrapper that runs it through Git bash so PowerShell and cmd can call `ssm-jump` by name, and adds that folder and the MySQL `bin` folder to the user `PATH`
- Checks that `ssm-jump`, `jq` and `mysql` run from Git bash, and that the `ssm-jump.cmd` wrapper runs
- Configures nothing else: the AWS profile and the database environment variables (`DB_ENVS`, `MYSQL_*`, `MYSQL_TUNNEL_<ENV>`) are left to the user

**Internal Dependencies:** None

**External Dependencies:** winget, PowerShell, Git-for-Windows bash, AWS CLI, Session Manager plugin, jq, MySQL client, curl

### sync-jira-release

**Purpose:** Synchronizes Jira releases with GitHub pull requests by extracting issue keys from PRs.

**Location:** `sync-jira-release`

**Key Components:**

- Git tag comparison for PR discovery
- Jira issue key extraction from PR descriptions
- Jira release version updates
- `install_jira_cli` / `ensure_gh_cli`: Tool bootstraps, invoked only after the arguments and environment have been validated

**Functionality:**

- Validates its three arguments (`<tag1> <tag2> <jira_release>`, bound to named variables) and the four required environment variables **before** installing anything
- Installs the Jira CLI when missing, resolving the latest release, downloading the platform archive, and verifying its SHA256 against the published `checksums.txt` before extraction
- Extracts Jira project key from PR template
- Finds all PRs between two git tags
- Extracts Jira issue keys from PR descriptions
- Updates issues with fix version in Jira
- Prints the link to the Jira release report, and never opens a browser

**Internal Dependencies:** None

**External Dependencies:** GitHub CLI (gh), Jira CLI

### generate-codeowners

**Purpose:** Generates CODEOWNERS file for GitHub repositories.

**Location:** `generate-codeowners`

**Key Components:**

- Positional arguments: build/deploy file owners (`$1`) and default owners (`$2`), both rejected when empty
- `IGNORED_EXCLUDES`: `find` exclusion array built from `github-build --get_ignored_folders`, overridable in tests via `GHB_IGNORED_EXCLUDES`
- `check_file`: Adds a per-pattern entry (`*.sh`, `Dockerfile`) only when at least one matching file exists
- Custom section preservation: `awk` extracts the lines between `# custom start` and `# custom end` before the file is rewritten

**Functionality:**

- Creates CODEOWNERS file with default owner assignments
- Assigns build/deploy files to specified maintainers
- Preserves custom sections between markers

**Internal Dependencies:** None

**External Dependencies:** github-build CLI, jq

### brew-resources.rb

**Purpose:** Generates Homebrew formula resource blocks for the runtime gem closure.

**Location:** `brew-resources.rb`

**Key Components:**

- `fetch_gem`: Downloads the `.gem` from RubyGems over HTTParty
- `required_ruby_version`: Reads the Ruby constraint from the downloaded gem, since the lockfile does not record it
- `homebrew_target`: Maps a gem platform to its `on_macos`/`on_linux` and `on_arm`/`on_intel` blocks, or to nothing when Homebrew cannot install it (Windows, Java, musl)
- `select_builds`: Keeps the platform gems of a name when they cover the four Homebrew targets and support the target Ruby, otherwise its source gem, and raises when neither supports it
- `format_resource`: Emits the Homebrew `resource` block, branching on `spec.platform` to produce `on_macos`/`on_linux` and `on_arm`/`on_intel` variants
- `default_group_dependencies`: Builds a `Bundler::Definition` from the `Gemfile`/`Gemfile.lock` pair and returns the dependencies declared in the `:default` group, so the `:development` group (rspec, rubocop, simplecov, webmock) is excluded
- `runtime_specs`: Walks the lockfile graph outward from those default-group dependencies and returns the specs actually reached, minus `bundler`, which ships with Ruby and is never vendored. Resolving the closure needs the `Gemfile`, not just the lockfile, so a missing `Gemfile` raises rather than silently falling back to every spec
- `run_brew_resources`: Emits the selected builds of each gem in that runtime closure with their `Digest::SHA256` checksum; `--ruby-version` sets the target Ruby and defaults to the running one

**Functionality:**

- Resolves the runtime gem closure from the `Gemfile`/`Gemfile.lock` pair, so development and test gems are not shipped in the formula
- Downloads gems from RubyGems to compute SHA256 checksums
- Outputs Homebrew formula resource blocks with platform-specific handling

**Internal Dependencies:** lib/cli_main.rb (CliMain)

**External Dependencies:** bundler, digest, httparty

### lib/cli_main.rb

**Purpose:** Shared helpers used by the top-level Ruby scripts for consistent error handling and command-line option parsing.

**Location:** `lib/cli_main.rb`

**Key Components:**

- `CliMain.run!`: Wraps a script's main block; rescues uncaught `StandardError`, prints the full message and backtrace (including the cause chain) to STDERR, and exits with status 1
- `CliMain.parse_options!`: Builds an `OptionParser` (with banner and caller-supplied `opts.on` definitions), registers a uniform `-h`/`--help` handler that prints usage and exits 0 (scripts must not redefine it), parses argv into an options hash, then raises `OptionParser::MissingArgument` if any mandatory keys are absent
- `CliMain.default_banner`: Derives the usage banner from `File.basename($PROGRAM_NAME)` so `--help` names the command as invoked (including the suffix-less `/usr/local/bin` symlinks created by the Dockerfile); scripts omit `banner:` and inherit it

**Functionality:**

- Centralizes the top-level rescue/exit logic previously repeated at the bottom of every Ruby script
- Provides a single mandatory-argument check shared across all option parsers

**Internal Dependencies:** None

**External Dependencies:** optparse

### lib/aws_sso.rb

**Purpose:** Lets the Ruby scripts use AWS SSO profiles as well as access-key profiles.

**Location:** `lib/aws_sso.rb`

**Key Components:**

- `AwsSso.profile?`: True when the profile has `sso_session` or `sso_start_url` in the AWS config file (`AWS_CONFIG_FILE`, else `~/.aws/config`)
- `AwsSso.with_sign_in`: Runs a block; on an expired SSO session (`InvalidSSOToken`, `InvalidSSOCredentials`, SSO `UnauthorizedException`) it runs `aws sso login --profile <profile>` once and retries when stdin is a terminal, else raises `AwsSso::SessionExpired` naming that command
- `AwsSso.login_command`: The `aws sso login` command for a profile

**Internal Dependencies:** None

**External Dependencies:** aws-sdk-core, shellwords

### Dockerfile

**Purpose:** Builds the container image that ships the toolkit and its runtime prerequisites.

**Location:** `Dockerfile`

**Functionality:**

- Based on `ubuntu:26.04`, installs build toolchains, Ruby/bundler, Go, `jq`, `pipx`, and SSH
- Installs the AWS CLI and the Session Manager plugin (repackaging the upstream `.deb` to fix missing shebangs, permissions, and `seelog.xml`)
- Creates the unprivileged `citools` user with a pinned uid/gid of 1001 (the base image already ships `ubuntu` at 1000, so an unpinned `useradd` could drift), grants it passwordless sudo, and adds `ubuntu` to the `citools` group
- Runs `bundle install` and symlinks seven executables into `/usr/local/bin` without their `.rb` suffix (`brew-resources`, `cycle-keys`, `deploy`, `encrypt-logs`, `generate-codeowners`, `linters`, `ssm-jump`); `sync-jira-release` is copied into the image but is not placed on `PATH`
- Declares a `HEALTHCHECK` in JSON form with an explicit `/bin/sh -c` (hadolint DL3025) and runs as the numeric uid `1001` rather than the name `citools` (hadolint DL3066), so a host or orchestrator matching by uid can resolve it

**Internal Dependencies:** All top-level scripts, `Gemfile`/`Gemfile.lock`

**External Dependencies:** Ubuntu packages, AWS CLI, Session Manager plugin

### Test suites

**Purpose:** Verifies the Ruby and shell tooling.

**Location:** `spec/` (RSpec), `tests/` (Bats)

**Key Components:**

- `spec/spec_helper.rb`: Loads every Ruby script, configures SimpleCov with an 80% line and branch coverage minimum, and provides `capture_stdout`
- `spec/*_spec.rb`: Unit specs for `brew-resources.rb`, `cycle-keys.rb`, `deploy.rb`, `encrypt-logs.rb`, `lib/aws_sso.rb`, and `lib/cli_main.rb`
- `tests/*.bats`: Bats suites for `Dockerfile`, `generate-codeowners`, `linters`, `README.md`, `ssm-jump`, `ssm-jump.install.bat`, and `sync-jira-release`
- `tests/readme.bats`: Guards the publicly published README against real email addresses, EC2 instance ids, and hostnames, which would leak personal data and client infrastructure

**Internal Dependencies:** All top-level scripts, `lib/cli_main.rb`

**External Dependencies:** rspec, simplecov, webmock, bats

### Continuous integration workflows

**Purpose:** Runs the linters, security scanners, and test suites on every change, and publishes the Docker image.

**Location:** `.github/workflows/`

**Key Components:**

- `build.yml`: Fan-out pipeline whose `variables` job (`cloud-officer/ci-actions/variables`) computes the `SKIP_LINTERS` / `SKIP_LICENSES` / `SKIP_TESTS` / `LINTERS` flags consumed by every downstream job; runs `actionlint`, `hadolint`, `markdownlint`, `rubocop`, `semgrep`, `shellcheck`, `trivy`, `yamllint`, a licenses/SOUP check, the `shell_script_unit_tests` (Bats) and `ruby_unit_tests` (RSpec) jobs across a `macos-latest` and `ubuntu-latest` matrix, and the `Docker Build (amd64)` / `Docker Build (arm64)` jobs that build the image without publishing it
- `docker.yml`: Auto-generated by `github-build` (`dockerhub_manager.rb`); publishes the image to Docker Hub via `cloud-officer/ci-actions/docker` on tag pushes, refusing to publish a tag whose commit is not on the default branch
- `auto-approve.yml`: Auto-generated by `github-build` (`auto_approve_manager.rb`); auto-approves same-repository pull requests opened by a code owner

**Functionality:**

- Gates pull requests on the same linters the `linters` script runs locally, so local and CI results agree
- Runs both test suites on pull requests and pushes to `master`, release branches (`[0-9]*`), `dependabot/**`, and tags
- Regenerates and checks `.soup.json` in the `licenses` job (`cloud-officer/ci-actions/soup`), so dependency and license drift fails the build

**Internal Dependencies:** `linters`, `spec/`, `tests/`, `Dockerfile`

**External Dependencies:** GitHub Actions, `cloud-officer/ci-actions` reusable actions, Docker Hub

### Linter and scanner configuration

**Purpose:** Supplies the rule sets and exclusions that both the local `linters` script and the CI linter jobs read, so the two produce identical results.

**Location:** Repository root

**Key Components:**

- `.rubocop.yml`, `.markdownlint-cli2.yaml`, `.yamllint.yml`, `.rspec`: Style and test-runner configuration for the Ruby, Markdown, YAML, and RSpec tooling
- `.hadolint.yaml`: Dockerfile rules waived for this image (`DL3003`, `DL3008`, `DL3009`, `DL3013`, `DL3018`, `DL3028`, `DL3033`, `DL3059`)
- `trivy.yaml`: Trivy configuration; `scan.skip-dirs` holds the directory exclusions. CVE, secret, and misconfiguration IDs belong in `.trivyignore`, not here
- `.trivyignore`: Repo-wide suppressions, one ID per line, each preceded by a comment recording why the finding does not apply
- `.semgrepignore`: Paths Semgrep skips, including test files, fixtures, and Claude Code `*.workflow.js` scripts
- `ghb:excluded-dirs` sentinels: The blocks between the start/end markers in `trivy.yaml`, `.semgrepignore`, `.yamllint.yml`, and `.markdownlint-cli2.yaml` are generated by `github-build` from `config/languages.yaml` and are overwritten on regeneration; project-specific entries go outside the markers

**Functionality:**

- Keeps local and CI linting on one rule set, since both invoke the same tools against these files
- Records every waived scanner finding next to its justification, so suppressions stay reviewable

**Internal Dependencies:** `linters`, `.github/workflows/build.yml`

**External Dependencies:** `github-build` CLI (regenerates the sentinel blocks)

## Software of Unknown Provenance

For the complete and detailed SOUP documentation, see [soup.md](soup.md).

All SOUP data is managed in [.soup.json](../.soup.json). The `soup.md` file is auto-generated and must not be edited directly.

## Critical algorithms

### Blue/Green Deployment Algorithm

**Purpose:** Safely deploy new AMIs to Auto Scaling Groups with zero-downtime.

**Location:** `deploy.rb` in main deployment logic (scaling section after CloudFormation updates)

**Implementation:**

1. Skip the ASG if every instance already runs the new AMI and no earlier rollout is unfinished. Otherwise record its capacity in the `deploy-rb:rollout-baseline` tag and suspend `AlarmNotification` and `AZRebalance`
2. Scale up ASG to double capacity plus buffer (configurable for production). If this or the next two steps fail or are interrupted, leave it scaled up and print the manual scale-down commands
3. Wait for every target to be healthy, and for at least the original count of instances on the new AMI to be ready
4. Allow a fixed 60 s warm-up period (`WARMUP`) for caches, then check the new instances again
5. Scale down to original capacity
6. Wait until only the original count of instances is left outside the terminating states, then resume autoscaling

**Parameters:**

- `asg_increase`: Additional instances during deployment (1 for non-prod, 3 for prod)
- `asg_multiplier`: Capacity multiplier (2x default)
- `preserve_desired_capacity`: Skip scaling, only update launch configuration
- `skip_scale_down`: Leave at increased capacity after deployment

### AWS Key Rotation Algorithm

**Purpose:** Safely rotate AWS IAM access keys with automatic cleanup.

**Location:** `cycle-keys.rb` in main credentials iteration block

**Implementation:**

1. List all access keys for the profile
2. Resolve the primary key's IAM user and key age, and abort unless the user matches `--username`
3. Check age of current key (threshold: 80 days, `KEY_AGE_DAYS_THRESHOLD`), skipping unless `--force`
4. Disable and delete any secondary keys — destructive, so it runs only after the guards above, never on a no-op path
5. Create new access key
6. Update credentials file with new key under an exclusive file lock, atomically (temp file, fsync, rename)
7. Poll IAM with the new key (`new_key_usable?`) until it authenticates, absorbing IAM's eventual consistency, and roll back through the still-active old key if it never does
8. Disable old key, signed with the new key's own credentials (retried on `InvalidClientTokenId` by `with_new_key_retry`)
9. Delete old key, with the same retry
10. On failure during steps 8 or 9, delete the newly created key and restore the original credentials

**Security Considerations:**

- Validates username matches expected value
- Supports force rotation regardless of key age
- Holds an exclusive `flock` on `~/.aws/credentials.lock` across the whole read-modify-write cycle to prevent concurrent runs from reverting each other's rotations
- Rollback path restores the original credentials if old-key disable/delete fails
- Every save of `~/.aws/credentials` is atomic, so a full disk, I/O error or killed process never leaves the file empty or half-written
- Secondary-key cleanup is gated behind the username and age checks, so a mismatched or too-young profile never loses keys

### Instance Lookup Algorithm

**Purpose:** Resolve EC2 instances by multiple identifier types.

**Location:** `ssm-jump` in target lookup section (after argument parsing)

**Implementation:**

1. If target matches `i-*` pattern, use as instance ID directly
2. If target matches IP address pattern, query by `private-ip-address`
3. If target matches `^[a-z0-9\-]+$`, query by `tag:Name`
4. Otherwise, reject the target with a fatal error
5. Return sorted list of matching instances

**Complexity:** O(n) where n is the number of matching instances

## Risk controls

### Authentication and Authorization

| Control               | Implementation                                     | Location                                                    |
|-----------------------|----------------------------------------------------|-------------------------------------------------------------|
| AWS Profile Selection | AWS-facing scripts require an explicit `--profile` | `cycle-keys.rb`, `deploy.rb`, `encrypt-logs.rb`, `ssm-jump` |
| Credential Isolation  | AWS SDK profile-based auth via `Aws.config.update` | `deploy.rb`, `encrypt-logs.rb`                              |
| AWS SSO Sessions      | Expired SSO sessions renewed with `aws sso login`  | `lib/aws_sso.rb`, `ssm-jump`                                |
| Username Validation   | Key rotation validates username matches expected   | `cycle-keys.rb` in username check                           |
| Environment Variables | Sensitive tokens passed via environment            | `sync-jira-release` in env var check                        |

### Input Validation

| Control                 | Implementation                                        | Location                                    |
|-------------------------|-------------------------------------------------------|---------------------------------------------|
| Required Parameters     | OptionParser with mandatory argument checking         | `parse_options!` in `lib/cli_main.rb`       |
| Target Validation       | Regex validation for instance identifiers             | `ssm-jump` in target lookup section         |
| Document Name Validation| SSM document name restricted to `[A-Za-z0-9_-]+`      | `ssm-jump` in argument validation section   |
| Forward String Checks   | Requires exactly three parts and numeric ports        | `ssm-jump` in forward validation section    |
| Injection-safe Payload  | SSM `--parameters` JSON built with `jq -n --arg`      | `ssm-jump` in port-forwarding section       |
| Git Tag Verification    | Validates tags exist before processing                | `sync-jira-release` in git tag validation   |
| Release Existence Check | Verifies Jira release exists before updates           | `sync-jira-release` in release check        |

### Supply Chain Integrity

| Control                | Implementation                                                                                       | Location                                   |
|------------------------|------------------------------------------------------------------------------------------------------|--------------------------------------------|
| hadolint Checksum      | Compares the download against its entry in the published `checksums.sha256`, aborts on mismatch      | `linters` in the hadolint install branch   |
| Trivy Signed Packages  | Installed from Aqua's GPG-signed apt repository rather than piping a remote script into a root shell | `linters` in the trivy install branch      |
| pmd Signature          | Distribution zip verified against PMD's published GPG release key before install                     | `linters` in the pmd install branch        |
| Jira CLI Checksum      | Verifies the release archive SHA256 against `checksums.txt`                                          | `sync-jira-release` in the install section |
| Session Manager Plugin | Repackages the upstream `.deb` to fix shebangs, permissions, and `seelog.xml`                        | `Dockerfile` in the AWS dependencies stage |
| Least-privilege Image  | Container runs as the pinned numeric uid `1001`, not root                                            | `Dockerfile` in the final `USER` directive |
| CI Security Scanning   | `semgrep` and `trivy` jobs gate every pull request                                                   | `.github/workflows/build.yml`              |
| SOUP / License Check   | `cloud-officer/ci-actions/soup` regenerates and checks `.soup.json`                                  | `.github/workflows/build.yml`              |

### Accepted Scanner Findings

Scanner suppressions are deliberate risk acceptances, so each one is recorded with the reason it does not apply. Reviewing these files is part of reviewing the security posture.

| Register         | Scope                                                              | Location         |
|------------------|--------------------------------------------------------------------|------------------|
| Trivy ignores    | Misconfiguration IDs waived repo-wide, each with an inline comment | `.trivyignore`   |
| Trivy skip-dirs  | Directories excluded from scanning                                 | `trivy.yaml`     |
| hadolint waivers | Dockerfile rules waived for this image                             | `.hadolint.yaml` |
| Semgrep excludes | Test files, fixtures, and workflow DSL scripts skipped             | `.semgrepignore` |

The accepted Trivy findings fall into three groups: conditions Trivy cannot evaluate (`AWS-0021`, `AWS-0079` set `StorageEncrypted` through `Fn::If`), baseline decisions to use AWS-managed keys instead of customer-managed keys (`AWS-0015`, `AWS-0017`, `AWS-0022`, `AWS-0078`, `AWS-0098`, `AWS-0132`), and intentional design choices (`AWS-0053` public load balancers, `AWS-0104` unrestricted egress with ingress restricted per security group, `AWS-0089` central log buckets that cannot log to themselves, `AWS-0070` RabbitMQ brokers, `AWS-0066` Lambda@Edge without X-Ray, `AWS-0123` MFA enforced through a customer-managed policy rather than an inline one).

### Container Image Scanning

The Docker image published to Docker Hub is deliberately **not** vulnerability-scanned (for example with Trivy in `image`
mode), neither on pull requests nor at publish time. This is a recorded decision, not a gap, and code reviews should not
raise it as a finding.

What the project controls is already checked on every pull request:

- **Ruby dependencies:** the `trivy` job in `.github/workflows/build.yml` scans the repository, including `Gemfile.lock`,
  which pins the gems the image installs
- **Dockerfile:** `hadolint` and Trivy's misconfiguration scanner check it, with waivers recorded in `.hadolint.yaml`
- **Image build:** the `Docker Build (amd64)` and `Docker Build (arm64)` jobs build the image without publishing it, so a
  Dockerfile or package-install regression fails the pull request instead of the release tag

An image scan adds only findings in content the project does not author: the `ubuntu:26.04` base image, its distribution
packages, and the upstream AWS CLI and Session Manager plugin binaries. Those are resolved when their maintainers publish
fixed releases, not by a change in this repository. The same evaluation on `soup`, which uses the same base image, found
every fixable HIGH finding in `/usr/bin/pebble`, a Go binary Canonical ships unpackaged in `ubuntu:26.04`. As a required
check, an image scan would block every pull request on upstream release timing without pointing at anything the project
can change.

### Error Handling

| Control                | Implementation                                                     | Location                                                   |
|------------------------|--------------------------------------------------------------------|------------------------------------------------------------|
| Exception Wrapping     | Top-level rescue blocks with stack traces                          | `CliMain.run!` in `lib/cli_main.rb`                        |
| Validation Errors      | CloudFormation validation error handling                           | `deploy.rb` in CloudFormation update section               |
| Stack State Monitoring | Checks for failed stack states                                     | `deploy.rb` in stack status check                          |
| SSM Parameter Rollback | Restores SSM snapshot when CFN update fails                        | `deploy.rb` in `restore_ssm_parameters`                    |
| ASG Capacity Rollback  | Restores the desired capacity when a deploy fails after scale-up   | `deploy.rb` in `run_rolling_deploy_with_capacity_rollback` |
| Key Rotation Rollback  | Re-activates original key, deletes new key, restores credentials   | `cycle-keys.rb` in `rollback_key_change`                   |
| Exit Codes             | Non-zero exit codes on failures                                    | All scripts                                                |

### Operational Safety

| Control             | Implementation                                            | Location                                              |
|---------------------|-----------------------------------------------------------|-------------------------------------------------------|
| Capacity Limits     | Respects ASG max_size constraints                         | `deploy.rb` in ASG update section                     |
| Health Checks       | Waits for ELB target health before proceeding             | `deploy.rb` in `wait_for_healthy_instances`           |
| Warm-up Period      | Fixed 60 s sleep for cache warming                        | `deploy.rb` in `WARMUP`                               |
| Polling Timeouts    | Wait loops raise after a bounded attempt count            | `deploy.rb` in `poll_until`                           |
| Secret Preservation | CFN `NoEcho` parameters updated with `use_previous_value` | `deploy.rb` in `mark_cfn_secrets_for_previous_value!` |

### Logging and Monitoring

| Control                | Implementation                                                  | Location                               |
|------------------------|-----------------------------------------------------------------|----------------------------------------|
| Progress Output        | Step-by-step status messages                                    | All scripts                            |
| AWS Operation Logging  | Logs SSM parameter updates, stack changes                       | `deploy.rb`                            |
| Stack Event Streaming  | Logs new CloudFormation stack events while the update is polled | `deploy.rb` in `wait_for_stack_update` |
| Linter Result Tracking | Tracks pass/fail status across all linters                      | `linters` in `FAILED` variable check   |

### Failure Modes

| Failure Mode                | Impact                | Mitigation                                          |
|-----------------------------|-----------------------|-----------------------------------------------------|
| AMI creation timeout        | Deployment blocked    | Extended waiter timeout (1024 attempts for workers) |
| Stack update failure        | Partial deployment    | SSM parameter snapshot/restore around CFN updates   |
| Key rotation failure        | Credentials unchanged | Exclusive file lock, rollback to original key       |
| Instance lookup failure     | Connection blocked    | Clear error messages with valid alternatives        |
| Linter installation failure | Build blocked         | Auto-installation with platform detection           |
| Bash 3.2 on macOS           | `linters` cannot run  | Re-exec under a Bash 4+, else explicit error        |

### Security Considerations

- **No hardcoded credentials**: All authentication via AWS profiles or environment variables
- **Secret parameters never retransmitted**: every `NoEcho` parameter declared in the stack template, the `CFN_KNOWN_SECRET_PARAMETERS` backstop (`DbPassword`, `MqPassword`, `SendGridApiKey`), and any parameter whose value is the `****` mask are updated with `use_previous_value` rather than being read and resent
- **Least privilege**: Scripts request only necessary AWS permissions
- **Audit trail**: CloudFormation and SSM operations are logged by AWS
- **Key lifecycle**: Automatic key rotation prevents credential staleness
- **Encryption at rest**: KMS encryption for CloudWatch logs
- **Verified downloads**: Third-party binaries fetched at install time (hadolint, Jira CLI) are SHA256-verified against publisher-provided checksums before being placed on `PATH`; pmd is GPG-signature-verified against PMD's published release key, and trivy is installed from Aqua's signed apt repository so every package is verified by apt. The Docker image verifies the AWS CLI installer against the AWS CLI Team key shipped in `aws-cli-pgp-key.asc`. The Session Manager plugin is the one exception: AWS publishes neither a signature nor a checksum for it, so it is fetched over HTTPS only. Versions stay floating-latest throughout — the checksum, signature, and repository key are the trust anchors, not a pinned version
- **No production identifiers in published docs**: `tests/readme.bats` fails the build if the README contains real emails, instance ids, or hostnames
