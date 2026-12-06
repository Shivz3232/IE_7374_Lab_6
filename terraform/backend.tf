# State lives in the bucket created by ../bootstrap.
# The bucket name is passed at init time (backend blocks can't use variables):
#   terraform init -backend-config="bucket=<project_id>-tfstate"
terraform {
  backend "gcs" {
    prefix = "lab6/social-api"
  }
}
