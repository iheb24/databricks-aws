output "vpc_id" {
  value       = aws_vpc.ingest.id
  description = "Dedicated Account A VPC ID hosting private ECS Fargate ingest."
}

output "private_subnet_id" {
  value       = aws_subnet.private.id
  description = "Private subnet ID for ECS Fargate tasks (zero public IPs)."
}

output "s3_vpc_endpoint_id" {
  value       = aws_vpc_endpoint.s3.id
  description = "Free S3 Gateway VPC Endpoint ID for private S3 writes."
}

output "security_group_id" {
  value       = aws_security_group.ecs_task.id
  description = "ECS task security group ID."
}

output "ecr_repository_url" {
  value       = aws_ecr_repository.duckdb_ingest.repository_url
  description = "Account A ECR repository URL for DuckDB ingest container images."
}

output "ecs_cluster_name" {
  value       = aws_ecs_cluster.sales_ingest.name
  description = "Account A ECS cluster name."
}

output "ecs_task_definition_arn" {
  value       = aws_ecs_task_definition.duckdb_ingest.arn
  description = "Account A ECS Fargate task definition ARN."
}

output "ecs_task_role_arn" {
  value       = aws_iam_role.ecs_task.arn
  description = "Zero-S3-permission ECS Task Role ARN proving UC credential vending."
}

output "oauth_secret_arn" {
  value       = aws_secretsmanager_secret.sales_duckdb_oauth.arn
  description = "Account A KMS-encrypted Secrets Manager ARN for ECS DuckDB OAuth2 credentials."
}

output "log_group_name" {
  value       = aws_cloudwatch_log_group.duckdb_ingest.name
  description = "KMS-encrypted CloudWatch log group for ECS Fargate ingest."
}
