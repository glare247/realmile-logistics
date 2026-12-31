terraform {
  backend "s3" {
    bucket       = "realmile-tfstate-824715900728"
    key          = "environments/dev/terraform.tfstate"
    region       = "us-east-2"
    encrypt      = true
    use_lockfile = true
  }
}
