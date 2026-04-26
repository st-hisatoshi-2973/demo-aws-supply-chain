variable "aws_region" {
  type    = string
  default = "ap-northeast-1"
}

variable "bucket_name" {
  type = string
}

variable "slack_webhook_url" {
  type      = string
  sensitive = true
  default   = ""
}