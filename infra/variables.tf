variable "aws_region" {
  description = "AWS region to deploy into."
  type        = string
  default     = "us-east-2"
}

variable "project" {
  description = "Short project name, used as a prefix for every resource."
  type        = string
  default     = "thermo"
}

variable "environment" {
  description = "Environment name (dev, staging, prod)."
  type        = string
  default     = "dev"
}

variable "device_ids" {
  description = "Thermostats to provision. Each one needs a CSR at certs/<id>/device.csr (scripts/create-device-csr.sh)."
  type        = list(string)
  default     = ["thermostat-001"]

  validation {
    condition     = alltrue([for id in var.device_ids : can(regex("^[A-Za-z0-9_-]{1,64}$", id))])
    error_message = "Device ids must match ^[A-Za-z0-9_-]{1,64}$."
  }
}

variable "telemetry_topic_prefix" {
  description = "MQTT topic prefix. Devices publish to <prefix>/<thingName>."
  type        = string
  default     = "telemetry"
}

variable "history_retention_days" {
  description = "How long per-reading history is kept in DynamoDB (TTL)."
  type        = number
  default     = 7
}

variable "raw_archive_glacier_after_days" {
  description = "Move raw telemetry objects to S3 Glacier Instant Retrieval after N days."
  type        = number
  default     = 90
}

variable "raw_archive_expiration_days" {
  description = "Delete raw telemetry objects after N days."
  type        = number
  default     = 365
}

variable "log_retention_days" {
  description = "CloudWatch Logs retention for every log group of the platform."
  type        = number
  default     = 14
}

variable "api_throttle_rate" {
  description = "Steady-state requests per second allowed on the support API."
  type        = number
  default     = 5
}

variable "api_throttle_burst" {
  description = "Burst requests allowed on the support API."
  type        = number
  default     = 20
}

variable "alarm_email" {
  description = "Email that receives alarm and budget notifications. Empty disables the subscription and the budget."
  type        = string
  default     = ""
}

variable "monthly_budget_usd" {
  description = "Monthly account budget (USD) used for cost alerts."
  type        = number
  default     = 5
}

variable "fleet_silence_minutes" {
  description = "Raise an alarm if no telemetry is processed for this many minutes."
  type        = number
  default     = 15
}

variable "force_destroy_buckets" {
  description = "Allow terraform destroy to delete non-empty buckets. True for this exercise, false in production."
  type        = bool
  default     = true
}

variable "table_deletion_protection" {
  description = "Enable DynamoDB deletion protection. False for this exercise, true in production."
  type        = bool
  default     = false
}

variable "api_domain_name" {
  description = "Optional custom hostname for the support API (e.g. api.example.com). Empty = AWS default URL."
  type        = string
  default     = ""
}

variable "mqtt_domain_name" {
  description = "Optional custom hostname devices connect to (e.g. mqtt.example.com). Empty = AWS IoT ATS endpoint."
  type        = string
  default     = ""
}

variable "custom_domains_validated" {
  description = "Set to true once the ACM certificate is ISSUED (validation CNAMEs created). Creates the API and IoT custom domains."
  type        = bool
  default     = false
}

variable "use_permissions_boundary" {
  description = "Attach the <project>-workload-boundary policy (created by scripts/bootstrap-deployer.sh) to every IAM role this stack creates. The least-privilege deployer can only create roles that carry it."
  type        = bool
  default     = true
}
