variable "aws_region" {
  description = "aws region"
  default     = "us-east-2"
  type        = string


}
variable "bucket_name" {
  description = "name of bucket"
  default     = "realmile-tfstate-824715900728"
  type        = string

}

variable "dynamodb_table" {
  default     = "realmile-tf-locks"
  description = "dynamodbt table "
  type        = string

}