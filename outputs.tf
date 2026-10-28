output "cluster_name" {
  value = module.eks.cluster_name
}

output "bucket_name" {
  value = aws_s3_bucket.files.bucket
}

output "backend_role_arn" {
  description = "Adnotacja ServiceAccount backendu w fileshare-gitops"
  value       = module.backend_irsa.arn
}

output "kubeconfig_command" {
  value = "aws eks update-kubeconfig --name ${module.eks.cluster_name} --region ${var.region}"
}
