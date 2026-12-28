# Plan-only tests with mocked providers: no AWS account or credentials needed.
#   terraform init -backend=false && terraform test
# They pin the secure defaults, so a change that loosens one fails here before review.

# terraform test also reads your terraform.tfvars, so without this block a filled-in one fails the
# tests of the defaults. null means the default in variables.tf, not a copy of it, so the tests still
# see a change there. tests/test_defaults.py checks that every input is listed.
variables {
  aws_region                   = null
  project_name                 = null
  environment                  = null
  owner                        = null
  vpc_cidr                     = null
  public_subnet_cidr           = null
  instance_type                = null
  allowed_ssh_cidr             = null
  flow_log_retention_days      = null
  ssh_key_name                 = null
  root_volume_size_gib         = null
  asset_version_retention_days = null
  allow_bucket_force_destroy   = null
  allowed_http_cidrs           = null
}

mock_provider "aws" {
  mock_data "aws_partition" {
    defaults = { partition = "aws" }
  }
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012" }
  }
  mock_data "aws_region" {
    defaults = { region = "eu-central-1" }
  }
  mock_data "aws_availability_zones" {
    defaults = {
      names = ["eu-central-1a", "eu-central-1b"]
    }
  }
  mock_data "aws_ec2_instance_type" {
    defaults = {
      supported_architectures = ["i386", "x86_64"]
    }
  }
  mock_data "aws_ssm_parameter" {
    defaults = {
      insecure_value = "ami-0123456789abcdef0"
    }
  }
  mock_data "aws_iam_policy_document" {
    defaults = {
      json = "{}"
    }
  }
}

mock_provider "random" {}

# The provider checks the flow log's destination ARN, and the mock's random strings aren't ARNs.
override_resource {
  target = aws_s3_bucket.flow_logs
  values = {
    arn = "arn:aws:s3:::aws-terraform-starter-flow-logs-mock"
  }
}

run "ssh_is_closed_by_default" {
  command = plan

  assert {
    condition     = alltrue([for rule in aws_security_group.web.ingress : rule.from_port != 22])
    error_message = "No SSH port may be open unless allowed_ssh_cidr is set."
  }
  assert {
    condition     = anytrue([for rule in aws_security_group.web.ingress : rule.from_port == 80])
    error_message = "HTTP (80) must stay open for the web server."
  }
}

run "session_manager_needs_no_open_port" {
  command = plan

  assert {
    condition     = aws_instance.web.iam_instance_profile == aws_iam_instance_profile.web.name
    error_message = "The instance must carry the Session Manager instance profile."
  }
  assert {
    condition     = aws_iam_role_policy_attachment.web_ssm.policy_arn == "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
    error_message = "The instance role must allow the SSM agent to register, and nothing more."
  }
}

run "allowed_ssh_cidr_opens_ssh_to_that_cidr_only" {
  command = plan

  variables {
    allowed_ssh_cidr = "203.0.113.7/32"
  }

  assert {
    condition = anytrue([
      for rule in aws_security_group.web.ingress :
      rule.from_port == 22 && rule.to_port == 22 && length(rule.cidr_blocks) == 1 && contains(rule.cidr_blocks, "203.0.113.7/32")
    ])
    error_message = "allowed_ssh_cidr must open port 22 to exactly that CIDR."
  }
}

run "ssh_open_to_the_whole_internet_is_refused" {
  command = plan

  variables {
    allowed_ssh_cidr = "0.0.0.0/0"
  }

  expect_failures = [var.allowed_ssh_cidr]
}

run "the_instance_has_an_encrypted_disk_and_imdsv2" {
  command = plan

  assert {
    condition     = aws_instance.web.root_block_device[0].encrypted
    error_message = "The root volume must be encrypted."
  }
  assert {
    condition     = aws_instance.web.metadata_options[0].http_tokens == "required"
    error_message = "IMDSv2 must be required (http_tokens = required)."
  }
}

run "the_bucket_is_private_versioned_encrypted_and_tls_only" {
  command = plan

  assert {
    condition = alltrue([
      aws_s3_bucket_public_access_block.assets.block_public_acls,
      aws_s3_bucket_public_access_block.assets.block_public_policy,
      aws_s3_bucket_public_access_block.assets.ignore_public_acls,
      aws_s3_bucket_public_access_block.assets.restrict_public_buckets,
    ])
    error_message = "All four public access blocks must be on."
  }
  assert {
    condition     = aws_s3_bucket_versioning.assets.versioning_configuration[0].status == "Enabled"
    error_message = "Versioning must be enabled."
  }
  assert {
    condition = anytrue([
      for rule in aws_s3_bucket_server_side_encryption_configuration.assets.rule :
      rule.apply_server_side_encryption_by_default[0].sse_algorithm == "AES256"
    ])
    error_message = "Objects must be encrypted at rest."
  }
  assert {
    condition = anytrue([
      for s in data.aws_iam_policy_document.assets_tls_only.statement :
      s.effect == "Deny" && anytrue([for c in s.condition : c.variable == "aws:SecureTransport" && contains(c.values, "false")])
    ])
    error_message = "The bucket policy must deny requests that don't use TLS."
  }
}

run "an_unknown_environment_is_refused" {
  command = plan

  variables {
    environment = "qa"
  }

  expect_failures = [var.environment]
}

run "the_ami_is_the_standard_amazon_linux_2023_image" {
  command = plan

  assert {
    condition     = data.aws_ssm_parameter.al2023_ami.name == "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
    error_message = "The AMI must come from AWS's public parameter for the standard AL2023 image, not a name filter."
  }
  assert {
    condition     = aws_instance.web.ami == "ami-0123456789abcdef0"
    error_message = "The instance must run the AMI the parameter names."
  }
}

run "a_graviton_instance_type_gets_the_arm64_ami" {
  command = plan

  variables {
    instance_type = "t4g.micro"
  }

  override_data {
    target = data.aws_ec2_instance_type.web
    values = {
      supported_architectures = ["arm64"]
    }
  }

  assert {
    condition     = data.aws_ssm_parameter.al2023_ami.name == "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-arm64"
    error_message = "An arm64 instance type must get the arm64 AL2023 AMI."
  }
}

# The next four runs share one state: the first creates the instance, the others plan against it.
# The mock does not know that a new AMI replaces an instance, so they check the planned ami.
run "the_server_is_created_with_the_current_ami" {
  command = apply

  assert {
    condition     = aws_instance.web.ami == "ami-0123456789abcdef0"
    error_message = "A new instance must run the AMI the parameter names."
  }
}

run "a_newer_ami_does_not_replace_the_running_server" {
  command = plan

  override_data {
    target = data.aws_ssm_parameter.al2023_ami
    values = {
      insecure_value = "ami-0fedcba9876543210"
    }
  }

  assert {
    condition     = aws_instance.web.ami == "ami-0123456789abcdef0"
    error_message = "A new AMI release must not change the running instance: ami forces a replacement."
  }
}

run "replacing_the_server_on_purpose_takes_the_newer_ami" {
  command = plan

  plan_options {
    replace = [aws_instance.web]
  }

  override_data {
    target = data.aws_ssm_parameter.al2023_ami
    values = {
      insecure_value = "ami-0fedcba9876543210"
    }
  }

  assert {
    condition     = aws_instance.web.ami == "ami-0fedcba9876543210"
    error_message = "terraform apply -replace=aws_instance.web must pick up the current AMI."
  }
}

run "moving_to_graviton_replaces_the_server_with_an_arm64_ami" {
  command = plan

  variables {
    instance_type = "t4g.micro"
  }

  override_data {
    target = data.aws_ec2_instance_type.web
    values = {
      supported_architectures = ["arm64"]
    }
  }
  override_data {
    target = data.aws_ssm_parameter.al2023_ami
    values = {
      insecure_value = "ami-0a64a64a64a64a64a"
    }
  }

  assert {
    condition     = aws_instance.web.ami == "ami-0a64a64a64a64a64a"
    error_message = "An x86_64 AMI does not boot on an arm64 type, so the instance must be replaced with the arm64 AMI."
  }
}

run "the_public_subnet_reaches_the_internet" {
  # The gateway and subnet IDs are only known after the mocked apply.
  command = apply

  assert {
    condition     = anytrue([for r in aws_route_table.public.route : r.cidr_block == "0.0.0.0/0" && r.gateway_id == aws_internet_gateway.main.id])
    error_message = "The public route table must send 0.0.0.0/0 to the internet gateway."
  }
  assert {
    condition = (
      aws_route_table_association.public.route_table_id == aws_route_table.public.id &&
      aws_route_table_association.public.subnet_id == aws_subnet.public.id
    )
    error_message = "The public subnet must use the public route table."
  }
  assert {
    condition     = aws_subnet.public.map_public_ip_on_launch
    error_message = "The web server gets its public IP from the subnet, so the subnet must assign one."
  }
}

run "a_changed_bootstrap_script_replaces_the_server" {
  command = plan

  # user_data only runs on the first boot, so an in-place update would never apply the change.
  assert {
    condition     = aws_instance.web.user_data_replace_on_change
    error_message = "A changed bootstrap script must replace the instance."
  }
}

run "the_default_security_group_allows_nothing" {
  # The rule sets are computed, so only known after an apply: the mocked one, no AWS involved.
  command = apply

  assert {
    condition     = length(aws_default_security_group.default.ingress) == 0 && length(aws_default_security_group.default.egress) == 0
    error_message = "The VPC's default security group must have no rules."
  }
}

run "the_vpc_records_its_traffic_in_flow_logs_that_expire" {
  command = plan

  assert {
    condition     = aws_flow_log.vpc.traffic_type == "ALL" && aws_flow_log.vpc.log_destination_type == "s3"
    error_message = "The VPC must log accepted and rejected traffic to S3, which needs no IAM role."
  }
  assert {
    condition     = aws_s3_bucket_lifecycle_configuration.flow_logs.rule[0].expiration[0].days == 30
    error_message = "Flow logs expire after flow_log_retention_days (30 by default), so the bucket does not grow forever."
  }
  assert {
    condition     = aws_s3_bucket_public_access_block.flow_logs.block_public_acls && aws_s3_bucket_public_access_block.flow_logs.restrict_public_buckets
    error_message = "The flow log bucket must block public access like the assets bucket."
  }
}

run "the_flow_log_bucket_is_an_output" {
  command = apply

  assert {
    condition     = output.flow_logs_bucket == aws_s3_bucket.flow_logs.bucket
    error_message = "The flow log bucket's name is an output, so you know where to read the logs."
  }
}

run "a_vpc_cidr_aws_cannot_create_is_refused" {
  command = plan

  # AWS only creates VPCs from /16 to /28; a /8 would fail at apply, after other resources exist.
  variables {
    vpc_cidr = "10.0.0.0/8"
  }

  expect_failures = [var.vpc_cidr]
}

run "a_vpc_cidr_that_is_not_a_cidr_is_refused" {
  command = plan

  variables {
    vpc_cidr = "10.0.0.0"
  }

  expect_failures = [var.vpc_cidr]
}

run "a_public_subnet_outside_the_vpc_is_refused" {
  command = plan

  variables {
    vpc_cidr           = "10.0.0.0/16"
    public_subnet_cidr = "10.1.1.0/24"
  }

  expect_failures = [aws_subnet.public]
}

run "a_public_subnet_larger_than_the_vpc_is_refused" {
  command = plan

  variables {
    vpc_cidr           = "10.0.0.0/24"
    public_subnet_cidr = "10.0.0.0/16"
  }

  expect_failures = [aws_subnet.public]
}

run "a_public_subnet_inside_a_custom_vpc_is_accepted" {
  command = plan

  variables {
    vpc_cidr           = "172.16.0.0/20"
    public_subnet_cidr = "172.16.15.0/24"
  }

  assert {
    condition     = aws_subnet.public.cidr_block == "172.16.15.0/24"
    error_message = "A subnet inside the VPC must be planned as given."
  }
}

run "the_flow_log_bucket_is_tls_only_and_writable_only_by_this_accounts_log_delivery" {
  # The statements name the bucket's ARN, which is only known after the mocked apply.
  command = apply

  assert {
    condition     = aws_s3_bucket_policy.flow_logs.bucket == aws_s3_bucket.flow_logs.id
    error_message = "The flow log bucket must have its own bucket policy, managed here."
  }
  assert {
    condition = anytrue([
      for s in data.aws_iam_policy_document.flow_logs.statement :
      s.effect == "Deny" && anytrue([for c in s.condition : c.variable == "aws:SecureTransport" && contains(c.values, "false")])
    ])
    error_message = "The flow log bucket policy must deny requests that don't use TLS, like the assets bucket's."
  }
  assert {
    condition = alltrue([
      for s in data.aws_iam_policy_document.flow_logs.statement :
      anytrue([for c in s.condition : c.test == "StringEquals" && c.variable == "aws:SourceAccount" && c.values == tolist(["123456789012"])])
      if s.effect == "Allow"
    ])
    error_message = "Log delivery may act only on behalf of this account (aws:SourceAccount), against the confused-deputy problem."
  }
  assert {
    condition = alltrue([
      for s in data.aws_iam_policy_document.flow_logs.statement :
      anytrue([for c in s.condition : c.test == "ArnLike" && c.variable == "aws:SourceArn" && c.values == tolist(["arn:aws:logs:eu-central-1:123456789012:*"])])
      if s.effect == "Allow"
    ])
    error_message = "Log delivery may act only for this account's log deliveries in this region (aws:SourceArn)."
  }
  assert {
    condition = anytrue([
      for s in data.aws_iam_policy_document.flow_logs.statement :
      s.effect == "Allow" && s.actions == toset(["s3:PutObject"]) &&
      s.resources == toset(["${aws_s3_bucket.flow_logs.arn}/AWSLogs/123456789012/*"]) &&
      one(s.principals).identifiers == toset(["delivery.logs.amazonaws.com"])
    ])
    error_message = "Log delivery must be able to write under AWSLogs/<account ID>/, where flow logs go."
  }
  assert {
    condition = anytrue([
      for s in data.aws_iam_policy_document.flow_logs.statement :
      s.effect == "Allow" && s.actions == toset(["s3:GetBucketAcl"]) &&
      s.resources == toset([aws_s3_bucket.flow_logs.arn]) &&
      one(s.principals).identifiers == toset(["delivery.logs.amazonaws.com"])
    ])
    error_message = "Log delivery must be able to read the bucket's ACL, which it checks before it writes."
  }
}

run "ipv6_ssh_is_refused" {
  command = plan
  variables {
    allowed_ssh_cidr = "2001:db8::/64"
  }
  expect_failures = [var.allowed_ssh_cidr]
}

run "noncanonical_worldwide_ssh_is_refused" {
  command = plan
  variables {
    allowed_ssh_cidr = "203.0.113.7/0"
  }
  expect_failures = [var.allowed_ssh_cidr]
}

run "invalid_ssh_is_refused" {
  command = plan
  variables {
    allowed_ssh_cidr = "not-a-cidr"
  }
  expect_failures = [var.allowed_ssh_cidr]
}

run "ssh_allows_an_ipv4_subnet" {
  command = plan
  variables {
    allowed_ssh_cidr = "203.0.113.0/24"
  }
  assert {
    condition = anytrue([
      for rule in aws_security_group.web.ingress :
      rule.from_port == 22 && contains(rule.cidr_blocks, "203.0.113.0/24")
    ])
    error_message = "An explicit IPv4 subnet must remain supported for SSH."
  }
}

run "fractional_flow_log_retention_is_refused" {
  command = plan
  variables {
    flow_log_retention_days = 1.5
  }
  expect_failures = [var.flow_log_retention_days]
}

run "zero_flow_log_retention_is_refused" {
  command = plan
  variables {
    flow_log_retention_days = 0
  }
  expect_failures = [var.flow_log_retention_days]
}

run "negative_flow_log_retention_is_refused" {
  command = plan
  variables {
    flow_log_retention_days = -1
  }
  expect_failures = [var.flow_log_retention_days]
}

run "flow_logs_can_expire_after_1_days" {
  command = plan
  variables {
    flow_log_retention_days = 1
  }
  assert {
    condition     = aws_s3_bucket_lifecycle_configuration.flow_logs.rule[0].expiration[0].days == 1
    error_message = "The lifecycle must use the requested whole number of days."
  }
}

run "flow_logs_can_expire_after_90_days" {
  command = plan
  variables {
    flow_log_retention_days = 90
  }
  assert {
    condition     = aws_s3_bucket_lifecycle_configuration.flow_logs.rule[0].expiration[0].days == 90
    error_message = "The lifecycle must use the requested whole number of days."
  }
}

run "malformed_subnet" {
  command = plan
  variables {
    public_subnet_cidr = "bad"
  }
  expect_failures = [var.public_subnet_cidr]
}


run "ipv6_subnet" {
  command = plan
  variables {
    public_subnet_cidr = "2001:db8::/64"
  }
  expect_failures = [var.public_subnet_cidr]
}


run "tiny_subnet" {
  command = plan
  variables {
    public_subnet_cidr = "10.0.1.0/29"
  }
  expect_failures = [var.public_subnet_cidr]
}

run "uppercase_project" {
  command = plan
  variables {
    project_name = "MyProject"
  }
  expect_failures = [var.project_name]
}


run "oversized_project" {
  command = plan
  variables {
    project_name = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  }
  expect_failures = [var.project_name]
}


run "shell_project" {
  command = plan
  variables {
    project_name = "demo;id"
  }
  expect_failures = [var.project_name]
}

run "null_inputs_use_safe_defaults" {
  command = plan
  variables {
    project_name            = null
    flow_log_retention_days = null
    public_subnet_cidr      = null
  }
  assert {
    condition     = var.project_name == "aws-terraform-starter" && var.flow_log_retention_days == 30 && var.public_subnet_cidr == "10.0.1.0/24"
    error_message = "null_inputs_use_safe_defaults failed."
  }
}

run "ssh_uses_the_requested_key_pair" {
  command = plan
  variables {
    ssh_key_name     = "lab-key"
    allowed_ssh_cidr = "203.0.113.7/32"
  }
  assert {
    condition     = aws_instance.web.key_name == "lab-key"
    error_message = "ssh_uses_the_requested_key_pair failed."
  }
}


run "empty_key_name" {
  command = plan
  variables {
    ssh_key_name = " "
  }
  expect_failures = [var.ssh_key_name]
}

run "custom_root_disk" {
  command = plan
  variables { root_volume_size_gib = 20 }
  assert {
    condition     = aws_instance.web.root_block_device[0].volume_size == 20 && aws_instance.web.root_block_device[0].encrypted
    error_message = "custom_root_disk failed."
  }
}


run "too_small_disk" {
  command = plan
  variables {
    root_volume_size_gib = 7
  }
  expect_failures = [var.root_volume_size_gib]
}


run "fractional_disk" {
  command = plan
  variables {
    root_volume_size_gib = 8.5
  }
  expect_failures = [var.root_volume_size_gib]
}

run "custom_asset_retention" {
  command = plan
  variables { asset_version_retention_days = 90 }
  assert {
    condition     = aws_s3_bucket_lifecycle_configuration.assets.rule[0].noncurrent_version_expiration[0].noncurrent_days == 90
    error_message = "custom_asset_retention failed."
  }
}

run "fractional_asset_retention" {
  command = plan
  variables {
    asset_version_retention_days = 1.5
  }
  expect_failures = [var.asset_version_retention_days]
}

run "nonempty_buckets_are_protected" {
  command = plan

  assert {
    condition     = !aws_s3_bucket.assets.force_destroy && !aws_s3_bucket.flow_logs.force_destroy
    error_message = "nonempty_buckets_are_protected failed."
  }
}

run "disposable_buckets_can_be_destroyed" {
  command = plan
  variables { allow_bucket_force_destroy = true }
  assert {
    condition     = aws_s3_bucket.assets.force_destroy && aws_s3_bucket.flow_logs.force_destroy
    error_message = "disposable_buckets_can_be_destroyed failed."
  }
}

run "connection_command_uses_selected_region" {
  command = apply
  variables { aws_region = "eu-west-1" }
  assert {
    condition     = output.session_manager_command == "aws ssm start-session --region 'eu-west-1' --target '${aws_instance.web.id}'"
    error_message = "connection_command_uses_selected_region failed."
  }
}

run "http_can_be_closed" {
  command = plan
  variables { allowed_http_cidrs = [] }
  assert {
    condition     = length(aws_security_group.web.ingress) == 0
    error_message = "http_can_be_closed failed."
  }
}

run "http_can_be_limited" {
  command = plan
  variables { allowed_http_cidrs = ["203.0.113.0/24"] }
  assert {
    condition     = alltrue([for rule in aws_security_group.web.ingress : rule.from_port != 80 || rule.cidr_blocks == tolist(["203.0.113.0/24"])])
    error_message = "http_can_be_limited failed."
  }
}

run "ipv6_http_cidr" {
  command = plan
  variables {
    allowed_http_cidrs = ["::/0"]
  }
  expect_failures = [var.allowed_http_cidrs]
}

run "iam_uses_provider_partition" {
  command = plan
  override_data {
    target = data.aws_partition.current
    values = { partition = "aws-cn" }
  }
  assert {
    condition     = aws_iam_role_policy_attachment.web_ssm.policy_arn == "arn:aws-cn:iam::aws:policy/AmazonSSMManagedInstanceCore"
    error_message = "iam_uses_provider_partition failed."
  }
}

run "no_owner_tag_unless_owner_is_set" {
  command = plan

  assert {
    condition     = local.default_tags == { Project = "aws-terraform-starter", Environment = "dev", ManagedBy = "Terraform" }
    error_message = "Without owner, the default tags must not name anyone."
  }
}

run "owner_becomes_a_tag" {
  command = plan
  variables { owner = "platform-team" }
  assert {
    condition     = local.default_tags["Owner"] == "platform-team"
    error_message = "owner must become the Owner tag."
  }
}

run "an_owner_aws_cannot_store_in_a_tag_is_refused" {
  command = plan
  variables {
    owner = "me & my team"
  }
  expect_failures = [var.owner]
}
