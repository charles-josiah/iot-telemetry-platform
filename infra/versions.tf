terraform {
  required_version = ">= 1.6"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.4"
    }
  }

  # State is local on purpose for this exercise (single operator, short-lived
  # environment). No secret material ends up in state: device private keys are
  # generated locally and only the CSR is sent to AWS. See README "Before production".
}
