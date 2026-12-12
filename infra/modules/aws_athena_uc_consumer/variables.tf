variable "prefix" {
  type        = string
  description = "Resource naming prefix."
}

variable "tags" {
  type        = map(string)
  description = "Common tags applied to AWS consumer resources."
  default     = {}
}
