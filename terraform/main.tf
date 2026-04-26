provider "aws" {
  region  = var.aws_region
  profile = "terraform-demo"
}

resource "aws_s3_bucket" "demo" {
  bucket = var.bucket_name
}

resource "aws_s3_object" "dummy" {
  bucket  = aws_s3_bucket.demo.id
  key     = "dummy-customer-data.txt"
  content = "This is dummy data for security training.\nNo real customer data is included.\n"
}

resource "aws_iam_user" "demo_user" {
  name = "demo-leaked-key-user"
}

resource "aws_iam_access_key" "demo_key" {
  user = aws_iam_user.demo_user.name
}

resource "aws_iam_user_policy" "demo_policy" {
  name = "demo-s3-read-only-policy"
  user = aws_iam_user.demo_user.name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "sts:GetCallerIdentity"
        ]
        Resource = "*"
      },
      {
        Effect = "Allow"
        Action = [
          "s3:ListBucket"
        ]
        Resource = aws_s3_bucket.demo.arn
      },
      {
        Effect = "Allow"
        Action = [
          "s3:GetObject"
        ]
        Resource = "${aws_s3_bucket.demo.arn}/*"
      }
    ]
  })
}

# CloudTrailログ保存用バケット
resource "aws_s3_bucket" "cloudtrail" {
  bucket        = "demo-cloudtrail-${var.bucket_name}"
  force_destroy = true
}

resource "aws_s3_bucket_policy" "cloudtrail" {
  bucket = aws_s3_bucket.cloudtrail.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "AWSCloudTrailAclCheck"
        Effect = "Allow"
        Principal = {
          Service = "cloudtrail.amazonaws.com"
        }
        Action   = "s3:GetBucketAcl"
        Resource = aws_s3_bucket.cloudtrail.arn
      },
      {
        Sid    = "AWSCloudTrailWrite"
        Effect = "Allow"
        Principal = {
          Service = "cloudtrail.amazonaws.com"
        }
        Action   = "s3:PutObject"
        Resource = "${aws_s3_bucket.cloudtrail.arn}/AWSLogs/*"
        Condition = {
          StringEquals = {
            "s3:x-amz-acl" = "bucket-owner-full-control"
          }
        }
      }
    ]
  })
}

# CloudTrail
resource "aws_cloudtrail" "demo" {
  name                          = "demo-cloudtrail"
  s3_bucket_name                = aws_s3_bucket.cloudtrail.id
  include_global_service_events = true
  is_multi_region_trail         = false
  enable_logging                = true

  event_selector {
    read_write_type           = "All"
    include_management_events = true

    # S3 GetObject などを検知するための Data Events
    data_resource {
      type   = "AWS::S3::Object"
      values = ["${aws_s3_bucket.demo.arn}/"]
    }
  }

  depends_on = [aws_s3_bucket_policy.cloudtrail]
}

# Lambda用IAMロール
resource "aws_iam_role" "slack_alert_lambda" {
  name = "demo-slack-alert-lambda-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Principal = {
          Service = "lambda.amazonaws.com"
        }
        Action = "sts:AssumeRole"
      }
    ]
  })
}

resource "aws_iam_role_policy" "slack_alert_lambda" {
  name = "demo-slack-alert-lambda-policy"
  role = aws_iam_role.slack_alert_lambda.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "logs:CreateLogGroup",
          "logs:CreateLogStream",
          "logs:PutLogEvents"
        ]
        Resource = "*"
      }
    ]
  })
}

# Lambdaコードをzip化
data "archive_file" "slack_alert_lambda" {
  type        = "zip"
  source_file = "${path.module}/lambda_slack_alert.js"
  output_path = "${path.module}/lambda_slack_alert.zip"
}

# Slack通知Lambda
resource "aws_lambda_function" "slack_alert" {
  function_name = "demo-slack-alert"
  role          = aws_iam_role.slack_alert_lambda.arn
  handler       = "lambda_slack_alert.handler"
  runtime       = "nodejs20.x"

  filename         = data.archive_file.slack_alert_lambda.output_path
  source_code_hash = data.archive_file.slack_alert_lambda.output_base64sha256

  environment {
    variables = {
      SLACK_WEBHOOK_URL = var.slack_webhook_url
    }
  }
}

# EventBridgeルール
resource "aws_cloudwatch_event_rule" "leaked_key_activity" {
  name        = "demo-leaked-key-activity"
  description = "Detect AWS API calls by demo-leaked-key-user"

  event_pattern = jsonencode({
    detail-type = ["AWS API Call via CloudTrail"]
    detail = {
      userIdentity = {
        userName = ["demo-leaked-key-user"]
      }
      eventName = [
        "GetCallerIdentity",
        "ListObjectsV2",
        "GetObject"
      ]
    }
  })
}

# EventBridge → Lambda
resource "aws_cloudwatch_event_target" "slack_alert" {
  rule      = aws_cloudwatch_event_rule.leaked_key_activity.name
  target_id = "demo-slack-alert"
  arn       = aws_lambda_function.slack_alert.arn
}

resource "aws_lambda_permission" "allow_eventbridge" {
  statement_id  = "AllowExecutionFromEventBridge"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.slack_alert.function_name
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.leaked_key_activity.arn
}