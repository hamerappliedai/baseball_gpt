# Continuous deployment from GitHub Actions (.github/workflows/deploy.yml).
#
# GitHub signs each workflow run with an OIDC token; AWS trusts that token
# directly, so no AWS keys are stored in GitHub. The role can be assumed only by
# workflow runs on this repo's main branch: pull requests (including ones from
# forks, since the repo is public) get a different token subject and are refused.
# The repo uses GitHub's immutable subject format, which names the owner and
# repo by ID too, so a renamed or re-created repo with the same name can't match.
#
# The deploy pushes new images under the mutable `latest` tag the task
# definitions use, then starts a new ECS deployment. ECS pins each deployment to
# the image digest it resolved at the time, so the circuit breaker rolls back to
# the previous image, and Terraform's task definitions never drift.

resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

data "aws_iam_policy_document" "github_assume" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["${var.github_oidc_subject}:ref:refs/heads/main"]
    }
  }
}

resource "aws_iam_role" "github_deploy" {
  name                 = "${local.name}-github-deploy"
  description          = "GitHub Actions deploys from ${var.github_repo} main"
  assume_role_policy   = data.aws_iam_policy_document.github_assume.json
  max_session_duration = 3600
}

locals {
  ops_task_family_arn = "arn:aws:ecs:${var.region}:${data.aws_caller_identity.current.account_id}:task-definition/${aws_ecs_task_definition.ops.family}:*"
  ops_task_arns       = "arn:aws:ecs:${var.region}:${data.aws_caller_identity.current.account_id}:task/${aws_ecs_cluster.main.name}/*"
}

data "aws_iam_policy_document" "github_deploy" {
  # Push images.
  statement {
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }
  statement {
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:GetDownloadUrlForLayer",
      "ecr:InitiateLayerUpload",
      "ecr:UploadLayerPart",
      "ecr:CompleteLayerUpload",
      "ecr:PutImage",
    ]
    resources = [for r in aws_ecr_repository.repo : r.arn]
  }

  # Run the ops task (migrate) and read its result and log.
  statement {
    actions   = ["ecs:RunTask"]
    resources = [local.ops_task_family_arn]
    condition {
      test     = "ArnEquals"
      variable = "ecs:cluster"
      values   = [aws_ecs_cluster.main.arn]
    }
  }
  statement {
    actions   = ["ecs:DescribeTasks"]
    resources = [local.ops_task_arns]
  }
  statement {
    actions   = ["iam:PassRole"]
    resources = [aws_iam_role.ops_execution.arn]
    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ecs-tasks.amazonaws.com"]
    }
  }
  statement {
    actions   = ["logs:GetLogEvents"]
    resources = ["${aws_cloudwatch_log_group.ops.arn}:log-stream:*"]
  }
  # Find the subnets and security group to run the ops task in.
  statement {
    actions   = ["ec2:DescribeSecurityGroups", "ec2:DescribeSubnets"]
    resources = ["*"]
  }

  # Roll the app service onto the new image and wait for it.
  statement {
    actions   = ["ecs:UpdateService", "ecs:DescribeServices"]
    resources = [aws_ecs_service.app.id]
  }
}

resource "aws_iam_role_policy" "github_deploy" {
  name   = "deploy"
  role   = aws_iam_role.github_deploy.id
  policy = data.aws_iam_policy_document.github_deploy.json
}
