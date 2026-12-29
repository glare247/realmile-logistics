#s3 bucket

resource "aws_s3_bucket" "s3_backend" {
  bucket = var.bucket_name
  lifecycle {

    prevent_destroy = true
    #checkov:skip=CKV_AWS_145:AWS-managed encryption is enough for this learning project
    #checkov:skip=CKV_AWS_144:Cross-region replication is not needed for a learning project and adds cost
    #checkov:skip=CKV_AWS_18:Access logging needs a second log bucket, not needed for this learning project
    #checkov:skip=CKV2_AWS_62:Event notifications are not needed for a Terraform state bucket
    #checkov:skip=CKV2_AWS_61:Lifecycle rule will be added later to expire old state versions
  }

  tags = {
    Name = "s3_backend"

  }
}

#versioning


resource "aws_s3_bucket_versioning" "versioning_s3" {
  bucket = aws_s3_bucket.s3_backend.id
  versioning_configuration {
    status = "Enabled"
  }
}

#encryption




resource "aws_s3_bucket_server_side_encryption_configuration" "my_encryption" {
  bucket = aws_s3_bucket.s3_backend.id

  rule {
    apply_server_side_encryption_by_default {

      sse_algorithm = "AES256"
    }
  }
}

#public access point

resource "aws_s3_bucket_public_access_block" "s3_public_access" {
  bucket = aws_s3_bucket.s3_backend.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

#Dynamo DB lock table

resource "aws_dynamodb_table" "dynamodb_table" {
  name         = var.dynamodb_table
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "LockID"
  #checkov:skip=CKV_AWS_119:AWS-owned encryption is enough for a lock table in this learning project
  lifecycle {
    prevent_destroy = true
  }

  server_side_encryption {
    enabled = true
  }

  point_in_time_recovery {
    enabled = true
  }

  attribute {
    name = "LockID"
    type = "S"
  }



  tags = {
    Name        = "dynamodb-table"
    Environment = "production"
  }
}
