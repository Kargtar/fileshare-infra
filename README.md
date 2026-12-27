# fileshare-infra

English | [Polski](README.pl.md)

OpenTofu code for the fileshare project, an app for sharing files temporarily on EKS. It creates
the AWS part (VPC, EKS, S3, IAM) and installs ArgoCD with a root app pointing to the `apps/` directory
in fileshare-gitops. ArgoCD deploys the rest.

Traffic from the internet hits an ALB, which routes `/` to the frontend and `/api` to the backend (with
Valkey for accounts and metadata). Files don't pass through the cluster: the backend issues presigned URLs, and the
browser uploads and downloads files directly from S3. Tofu creates the VPC, EKS, S3, IAM and ArgoCD.
The ALB and the apps themselves come from the gitops repository.

## Contents

| File | What it creates |
|---|---|
| `versions.tf` | Providers: `aws` and `helm`, which logs in to the new cluster with `aws eks get-token` |
| `variables.tf` | `region`, `name`, `gitops_repo`, `cors_origins`, all with default values |
| `vpc.tf` | VPC `10.0.0.0/16`, 2 public and 2 private subnets across 2 zones, internet gateway, 1 NAT gateway |
| `eks.tf` | EKS 1.37, node group (2× t3.medium in private subnets), vpc-cni, coredns, kube-proxy, EBS CSI driver |
| `s3.tf` | Bucket for the files: deletion after 8 days, CORS for uploads straight from the browser |
| `iam.tf` | IRSA roles for the backend (`s3:GetObject`/`PutObject` on the bucket), the LB controller and the EBS CSI driver |
| `addons.tf` | Helm: AWS Load Balancer Controller, metrics-server, ArgoCD, root app (`argocd-apps`) |
| `outputs.tf` | `cluster_name`, `bucket_name`, `backend_role_arn`, `kubeconfig_command` |

## Creation order

Tofu works out the order from references between resources and creates independent things in parallel:

1. VPC → EKS cluster → node group. `vpc-cni` is installed before the nodes join
   (`before_compute`).
2. The S3 bucket is created in parallel. The backend policy waits for its ARN.
3. The IRSA roles wait for the cluster's OIDC provider.

Then explicit `depends_on` for dependencies tofu can't see on its own:

4. The LB controller and metrics-server wait for the whole `module.eks`, so the nodes exist before Helm
   starts waiting for pods.
5. ArgoCD waits for the LB controller. Its webhook would reject Services until it has running
   pods.
6. The root app waits for ArgoCD, because it needs the `Application` CRD.

Helm waits until the pods are ready, so each step is actually working before the next one starts.

## Design decisions

- **Tofu installs ArgoCD, and ArgoCD installs everything else.** Tofu only handles what needs to know
  about AWS. Everything about the apps lives in Git.
- **App of apps.** There is one main application (root). New apps are added with a commit, not
  with `tofu apply`.
- **Root app from the `argocd-apps` chart.** The `kubernetes_manifest` resource needs an existing cluster
  already at `plan` time, which breaks the first apply.
- **IRSA instead of access keys.** The pod's ServiceAccount (`fileshare/backend`) gets temporary
  credentials for a single bucket. There are no secrets to store or rotate.
- **S3 deletes files after 8 days, Valkey after 7.** The Valkey TTL invalidates the link first, so a file
  never disappears while its link still works.

## Requirements and login

You need `tofu` (1.13 or newer) and `aws` CLI v2, logged in to a role that can create IAM
resources. `AdministratorAccess` works, `PowerUserAccess` doesn't. Tofu doesn't ask for credentials,
it uses the standard AWS chain (`AWS_PROFILE`, environment variables, `~/.aws`).

With IAM Identity Center on a machine without a GUI:

```sh
export AWS_EC2_METADATA_DISABLED=true   # otherwise the CLI silently hangs querying 169.254.169.254
export AWS_REGION=eu-central-1
aws configure sso --use-device-code --no-browser   # once; start URL = https://d-….awsapps.com/start
export AWS_PROFILE=<profile>
aws sso login --use-device-code --no-browser       # when the session expires
aws sts get-caller-identity
```

## Usage

```sh
tofu init
tofu apply # ~15–20 min
$(tofu output -raw kubeconfig_command)
```

The gitops repository has to match this:
- `apps/` contains ArgoCD applications, on the `main` branch, with the
  `resources-finalizer.argocd.argoproj.io` finalizer.
- The backend runs as the `backend` ServiceAccount in the `fileshare` namespace, annotated with
  `eks.amazonaws.com/role-arn: <backend_role_arn>`.
- `bucket_name` goes into the backend ConfigMap.
- The Ingress has `ingressClassName: alb`.

ArgoCD UI:

```sh
kubectl -n argocd port-forward svc/argocd-server 8080:443   # https://localhost:8080, user admin
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
```

## Checking IRSA

```sh
kubectl create ns fileshare && kubectl -n fileshare create sa backend
kubectl -n fileshare annotate sa backend eks.amazonaws.com/role-arn=$(tofu output -raw backend_role_arn)
kubectl -n fileshare run irsa-test --rm -it --image=amazon/aws-cli --env BUCKET=$(tofu output -raw bucket_name) \
  --overrides='{"apiVersion":"v1","spec":{"serviceAccountName":"backend"}}' --command -- bash
# inside: aws sts get-caller-identity              -> assumed-role/fileshare-backend/…
#         aws s3 cp /etc/hostname s3://$BUCKET/t   -> works
#         aws s3 ls s3://$BUCKET                   -> AccessDenied (no ListBucket, as intended)
kubectl delete ns fileshare
```

## Where to find resources

- `tofu state list` and `tofu state show <address>` give the exact IDs and ARNs.
- Everything tofu creates has the tag `Project = fileshare`. You can search for it in **Resource Groups
  & Tag Editor → Tag Editor**, region eu-central-1 plus Global.
- The ALB isn't in the tofu state. The LB controller creates it, and it has the tag
  `elbv2.k8s.aws/cluster = fileshare`.
- The OIDC provider for IRSA is in **IAM → Identity providers**. The *OIDC identity providers* list
  in the EKS console is a different feature (external login for kubectl) and stays empty.

## Costs

For eu-central-1:

| Item | Per hour |
|---|---|
| EKS control plane | $0.100 |
| 2× t3.medium | $0.096 |
| NAT gateway | $0.052 |
| ALB (when an Ingress exists) | ~$0.035 |
| Public IPv4, EBS, KMS | ~$0.021 |
| **Total** | **≈ $0.30/h** (~$7.30/day, ~$220/month) |

## Teardown

As long as there's no Ingress in the cluster, `tofu destroy` alone is enough. Once the gitops repository
has created an Ingress (and the LB controller an ALB), you have to delete the root app first:

```sh
kubectl -n argocd delete application root   # cascades to the apps and their resources, including the Ingress
aws elbv2 describe-load-balancers --query 'LoadBalancers[].LoadBalancerName'   # wait until k8s-fileshar-… is gone
kubectl get pv   # wait until the Valkey disk is gone too, otherwise it stays in AWS
tofu destroy
```

Deleting just the Ingress isn't enough, because ArgoCD (`selfHeal`) recreates it right away. Without
this step `tofu destroy` uninstalls the LB controller before it has a chance to delete the ALB, and the
orphaned ALB blocks deleting the VPC. The apps in `apps/` of the gitops repository also need the
`resources-finalizer.argocd.argoproj.io` finalizer, so the cascade reaches their resources.
