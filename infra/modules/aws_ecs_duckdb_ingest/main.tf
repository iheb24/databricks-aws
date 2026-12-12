data "aws_availability_zones" "available" {
  state = "available"
}

data "aws_region" "current" {}

locals {
  az_name    = data.aws_availability_zones.available.names[0]
  region     = data.aws_region.current.region
  name_stem  = "${var.prefix}-sales-duckdb-ingest"
  image_uri  = "${aws_ecr_repository.duckdb_ingest.repository_url}:${var.image_tag}"
  secret_arn = aws_secretsmanager_secret.sales_duckdb_oauth.arn
}

resource "aws_vpc" "ingest" {
  cidr_block           = "10.20.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = merge(var.tags, { Name = "${var.prefix}-sales-ingest-vpc" })
}

resource "aws_default_security_group" "default" {
  vpc_id = aws_vpc.ingest.id
  tags   = merge(var.tags, { Name = "${var.prefix}-sales-ingest-default-sg-locked" })
}

resource "aws_internet_gateway" "ingest" {
  vpc_id = aws_vpc.ingest.id
  tags   = merge(var.tags, { Name = "${var.prefix}-sales-ingest-igw" })
}

resource "aws_subnet" "public" {
  vpc_id                  = aws_vpc.ingest.id
  cidr_block              = "10.20.0.0/24"
  availability_zone       = local.az_name
  map_public_ip_on_launch = false
  tags                    = merge(var.tags, { Name = "${var.prefix}-sales-ingest-public-${local.az_name}" })
}

resource "aws_subnet" "private" {
  vpc_id                  = aws_vpc.ingest.id
  cidr_block              = "10.20.1.0/24"
  availability_zone       = local.az_name
  map_public_ip_on_launch = false
  tags                    = merge(var.tags, { Name = "${var.prefix}-sales-ingest-private-${local.az_name}" })
}

resource "aws_eip" "nat" {
  domain = "vpc"
  tags   = merge(var.tags, { Name = "${var.prefix}-sales-ingest-nat-eip" })
}

resource "aws_nat_gateway" "ingest" {
  allocation_id = aws_eip.nat.id
  subnet_id     = aws_subnet.public.id
  tags          = merge(var.tags, { Name = "${var.prefix}-sales-ingest-nat" })

  depends_on = [aws_internet_gateway.ingest]
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.ingest.id
  tags   = merge(var.tags, { Name = "${var.prefix}-sales-ingest-public-rt" })

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.ingest.id
  }
}

resource "aws_route_table_association" "public" {
  subnet_id      = aws_subnet.public.id
  route_table_id = aws_route_table.public.id
}

resource "aws_route_table" "private" {
  vpc_id = aws_vpc.ingest.id
  tags   = merge(var.tags, { Name = "${var.prefix}-sales-ingest-private-rt" })

  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.ingest.id
  }
}

resource "aws_route_table_association" "private" {
  subnet_id      = aws_subnet.private.id
  route_table_id = aws_route_table.private.id
}

# Keeps 100% of DuckDB -> S3 Parquet/Delta data writes on the private AWS backbone at $0.
resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.ingest.id
  service_name      = "com.amazonaws.${local.region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_route_table.private.id]
  tags              = merge(var.tags, { Name = "${var.prefix}-sales-s3-gateway-vpce" })
}

resource "aws_ecr_repository" "duckdb_ingest" {
  name                 = local.name_stem
  image_tag_mutability = "IMMUTABLE"
  force_delete         = true
  tags                 = var.tags

  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "KMS"
    kms_key         = var.kms_key_arn
  }
}

resource "aws_ecr_lifecycle_policy" "duckdb_ingest" {
  repository = aws_ecr_repository.duckdb_ingest.name

  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Keep last 5 immutable ingest images"
        selection = {
          tagStatus   = "any"
          countType   = "imageCountMoreThan"
          countNumber = 5
        }
        action = {
          type = "expire"
        }
      }
    ]
  })
}

resource "aws_cloudwatch_log_group" "duckdb_ingest" {
  name              = "/ecs/${local.name_stem}"
  retention_in_days = 7
  kms_key_id        = var.kms_key_arn
  tags              = var.tags
}

resource "aws_secretsmanager_secret" "sales_duckdb_oauth" {
  name                    = "${var.prefix}/sales-duckdb-oauth2"
  description             = "Ephemeral OAuth2 SP credentials for Account A DuckDB ECS Fargate UC ingest (populated imperatively)"
  kms_key_id              = var.kms_key_arn
  recovery_window_in_days = 0
  tags                    = var.tags
}

resource "aws_ecs_cluster" "sales_ingest" {
  name = "${var.prefix}-sales-ingest-cluster"
  tags = var.tags

  setting {
    name  = "containerInsights"
    value = "disabled"
  }
}

resource "aws_ecs_cluster_capacity_providers" "sales_ingest" {
  cluster_name       = aws_ecs_cluster.sales_ingest.name
  capacity_providers = ["FARGATE", "FARGATE_SPOT"]

  default_capacity_provider_strategy {
    capacity_provider = "FARGATE"
    weight            = 1
  }
}

resource "aws_iam_role" "ecs_execution" {
  name = "${var.prefix}-sales-ecs-execution-role"
  tags = var.tags

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Principal = {
          Service = "ecs-tasks.amazonaws.com"
        }
        Action = "sts:AssumeRole"
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "ecs_execution_managed" {
  role       = aws_iam_role.ecs_execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

resource "aws_iam_role_policy" "ecs_execution_secret" {
  name = "${var.prefix}-sales-ecs-secret-decrypt"
  role = aws_iam_role.ecs_execution.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["secretsmanager:GetSecretValue"]
        Resource = [local.secret_arn]
      },
      {
        Effect   = "Allow"
        Action   = ["kms:Decrypt", "kms:DescribeKey"]
        Resource = [var.kms_key_arn]
      },
    ]
  })
}

# Intentionally ZERO S3 IAM permissions or data policies: all S3 writes use UC-vended STS creds.
resource "aws_iam_role" "ecs_task" {
  name = "${var.prefix}-sales-duckdb-ecs-task-role"
  tags = var.tags

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Principal = {
          Service = "ecs-tasks.amazonaws.com"
        }
        Action = "sts:AssumeRole"
      }
    ]
  })
}

resource "aws_security_group" "ecs_task" {
  name        = "${var.prefix}-sales-duckdb-ecs-sg"
  description = "Private subnet ECS task SG (zero ingress, TLS 443 egress only)"
  vpc_id      = aws_vpc.ingest.id
  tags        = merge(var.tags, { Name = "${var.prefix}-sales-duckdb-ecs-sg" })

  # trivy:ignore:AVD-AWS-0104 Trial Databricks control plane is public HTTPS; Enterprise tier uses FE PrivateLink.
  egress {
    description = "Allow TLS 443 outbound via S3 Gateway Endpoint and NAT Gateway to Databricks UC control plane"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_ecs_task_definition" "duckdb_ingest" {
  family                   = local.name_stem
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = "512"
  memory                   = "1024"
  execution_role_arn       = aws_iam_role.ecs_execution.arn
  task_role_arn            = aws_iam_role.ecs_task.arn
  tags                     = var.tags

  ephemeral_storage {
    size_in_gib = 21
  }

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = var.cpu_architecture
  }

  container_definitions = jsonencode([
    {
      name                   = "duckdb-ingest"
      image                  = local.image_uri
      essential              = true
      readonlyRootFilesystem = true
      linuxParameters = {
        tmpfs = [
          {
            containerPath = "/tmp"
            size          = 256
            mountOptions  = ["rw", "noexec", "nosuid", "nodev"]
          }
        ]
      }
      environment = [
        {
          name  = "DATABRICKS_HOST"
          value = var.databricks_host
        },
        {
          name  = "AWS_REGION"
          value = local.region
        },
        {
          name  = "UC_CATALOG"
          value = "sales_domain"
        },
        {
          name  = "UC_SCHEMA"
          value = "bronze"
        }
      ]
      secrets = [
        {
          name      = "DATABRICKS_SP_CLIENT_ID"
          valueFrom = "${local.secret_arn}:CLIENT_ID::"
        },
        {
          name      = "DATABRICKS_SP_CLIENT_SECRET"
          valueFrom = "${local.secret_arn}:CLIENT_SECRET::"
        }
      ]
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.duckdb_ingest.name
          "awslogs-region"        = local.region
          "awslogs-stream-prefix" = "ecs"
        }
      }
    }
  ])
}
