variable "region" {
  type    = string
  default = "eu-central-1"
}

variable "name" {
  type    = string
  default = "fileshare"
}

variable "gitops_repo" {
  type    = string
  default = "https://github.com/Kargtar/fileshare-gitops.git"
}

variable "cors_origins" {
  description = "Originy, z których przeglądarka może wysyłać i pobierać pliki bezpośrednio z S3"
  type        = list(string)
  default     = ["*"]
}
