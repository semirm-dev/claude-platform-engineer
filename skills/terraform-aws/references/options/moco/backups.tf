# Daily dumps + binlogs, written by MOCO's backup job. MOCO never deletes old backups, so
# the bucket expires them, and the backup role can't delete anything itself.
resource "aws_s3_bucket" "mysql_backups" {
  bucket = "${var.account}-mysql-backups"
}

resource "aws_s3_bucket_public_access_block" "mysql_backups" {
  bucket                  = aws_s3_bucket.mysql_backups.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "mysql_backups" {
  bucket = aws_s3_bucket.mysql_backups.id

  versioning_configuration {
    status = "Enabled" # an overwrite or delete keeps the old object
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "mysql_backups" {
  bucket = aws_s3_bucket.mysql_backups.id

  rule {
    id     = "expire"
    status = "Enabled"
    filter {}
    expiration {
      days = var.prod ? 30 : 7
    }
    noncurrent_version_expiration {
      noncurrent_days = 7
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  depends_on = [aws_s3_bucket_versioning.mysql_backups]
}

data "aws_iam_policy_document" "mysql_backup" {
  statement {
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.mysql_backups.arn]
  }
  statement {
    actions   = ["s3:GetObject", "s3:PutObject", "s3:AbortMultipartUpload"]
    resources = ["${aws_s3_bucket.mysql_backups.arn}/*"]
  }
}

resource "aws_iam_role_policy" "mysql_backup" {
  name   = "backups"
  role   = aws_iam_role.pod["mysql-backup"].name
  policy = data.aws_iam_policy_document.mysql_backup.json
}
