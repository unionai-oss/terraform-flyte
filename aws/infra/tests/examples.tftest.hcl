# Plans this root against each examples/aws/infra/*.tfvars; see the comment on the run below.

mock_provider "aws" {
  mock_data "aws_availability_zones" {
    defaults = {
      names = ["zone-a", "zone-b", "zone-c"]
    }
  }

  mock_data "aws_caller_identity" {
    defaults = {
      account_id = format("%012d", 1)
      arn        = format("arn:aws:iam::%012d:user/test", 1)
    }
  }

  mock_data "aws_iam_session_context" {
    defaults = {
      issuer_arn = format("arn:aws:iam::%012d:role/test", 1)
    }
  }

  mock_data "aws_partition" {
    defaults = {
      partition  = "aws"
      dns_suffix = "amazonaws.com"
    }
  }

  mock_data "aws_iam_policy_document" {
    defaults = {
      json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}"
    }
  }
}

mock_provider "random" {}

override_resource {
  target          = random_id.suffix
  override_during = plan
  values = {
    hex = "abcd1234"
  }
}

# Plans this root against each examples/aws/infra/*.tfvars (checks.sh makes its values each run's variables). No
# variables block: the values come from the example.
run "example_plans" {
  command = plan

  assert {
    condition     = output.region != ""
    error_message = "the example sets a region"
  }

  # No example sets data_retention_days, so every shipped configuration gets the default rule.
  assert {
    condition     = one(one(aws_s3_bucket_lifecycle_configuration.this[0].rule).expiration).days == 30
    error_message = "every example gets the default rule: delete at 30 days; an example that sets data_retention_days needs its own assertion"
  }
}
