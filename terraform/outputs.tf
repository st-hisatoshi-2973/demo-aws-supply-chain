output "demo_access_key_id" {
  value = aws_iam_access_key.demo_key.id
}

output "demo_secret_access_key" {
  value     = aws_iam_access_key.demo_key.secret
  sensitive = true
}

output "demo_bucket_name" {
  value = aws_s3_bucket.demo.bucket
}