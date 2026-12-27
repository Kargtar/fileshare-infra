# fileshare-infra

[English](README.md) | Polski

Kod OpenTofu dla projektu fileshare, czyli tymczasowego udostępniania plików na EKS. Tworzy
część AWS (VPC, EKS, S3, IAM) i instaluje ArgoCD z root appem wskazującym na katalog `apps/`
w fileshare-gitops. Resztę wdraża już ArgoCD.

Ruch z internetu trafia na ALB, który kieruje `/` do frontendu, a `/api` do backendu (z Valkey
na konta i metadane). Pliki nie przechodzą przez klaster: backend wydaje presigned URL-e, a przeglądarka
wysyła i pobiera pliki bezpośrednio z S3. Tofu tworzy VPC, EKS, S3, IAM i ArgoCD. ALB i same
aplikacje pochodzą z repozytorium gitops.

## Zawartość

| Plik | Co tworzy |
|---|---|
| `versions.tf` | Providery: `aws` oraz `helm`, który loguje się do nowego klastra przez `aws eks get-token` |
| `variables.tf` | `region`, `name`, `gitops_repo`, `cors_origins`, wszystkie z wartościami domyślnymi |
| `vpc.tf` | VPC `10.0.0.0/16`, po 2 podsieci publiczne i prywatne w 2 strefach, internet gateway, 1 NAT gateway |
| `eks.tf` | EKS 1.37, grupa węzłów (2× t3.medium w podsieciach prywatnych), vpc-cni, coredns, kube-proxy, sterownik EBS CSI |
| `s3.tf` | Bucket na pliki: usuwanie po 8 dniach, CORS do wysyłania plików prosto z przeglądarki |
| `iam.tf` | Role IRSA dla backendu (`s3:GetObject`/`PutObject` na bucket), LB controllera i sterownika EBS CSI |
| `addons.tf` | Helm: AWS Load Balancer Controller, metrics-server, ArgoCD, root app (`argocd-apps`) |
| `outputs.tf` | `cluster_name`, `bucket_name`, `backend_role_arn`, `kubeconfig_command` |

## Kolejność tworzenia

Tofu ustala kolejność na podstawie referencji między zasobami, a niezależne rzeczy robi równolegle:

1. VPC → klaster EKS → grupa węzłów. `vpc-cni` jest instalowany przed dołączeniem węzłów
   (`before_compute`).
2. Bucket S3 powstaje równolegle. Polityka backendu czeka na jego ARN.
3. Role IRSA czekają na providera OIDC klastra.

Potem jawne `depends_on`, dla zależności, których tofu sam nie widzi:

4. LB controller i metrics-server czekają na cały `module.eks`, żeby węzły istniały, zanim Helm
   zacznie czekać na pody.
5. ArgoCD czeka na LB controller. Jego webhook odrzucałby Service'y, dopóki nie ma działających
   podów.
6. Root app czeka na ArgoCD, bo potrzebuje CRD `Application`.

Helm czeka, aż pody będą gotowe, więc każdy krok faktycznie działa, zanim ruszy następny.

## Decyzje projektowe

- **Tofu instaluje ArgoCD, a ArgoCD całą resztę.** Tofu zajmuje się tylko tym, co wymaga wiedzy
  o AWS. Wszystko, co dotyczy aplikacji, jest w Gicie.
- **App of apps.** Jest jedna główna aplikacja (root). Nowe aplikacje dodaje się commitem, a nie
  `tofu apply`.
- **Root app z charta `argocd-apps`.** Zasób `kubernetes_manifest` wymaga istniejącego klastra
  już przy `plan`, co psuje pierwszy apply.
- **IRSA zamiast kluczy dostępowych.** ServiceAccount poda (`fileshare/backend`) dostaje
  tymczasowe poświadczenia do jednego bucketu. Nie ma sekretów do przechowywania ani rotowania.
- **S3 usuwa pliki po 8 dniach, Valkey po 7.** TTL w Valkey pierwszy unieważnia link, więc plik
  nigdy nie zniknie, póki link jeszcze działa.

## Wymagania i logowanie

Potrzebne są `tofu` (1.13 lub nowszy) i `aws` CLI v2, zalogowane na rolę, która może tworzyć
zasoby IAM. `AdministratorAccess` działa, `PowerUserAccess` nie. Tofu nie pyta o dane logowania,
tylko korzysta ze standardowego łańcucha AWS (`AWS_PROFILE`, zmienne środowiskowe, `~/.aws`).

Z IAM Identity Center na maszynie bez GUI:

```sh
export AWS_EC2_METADATA_DISABLED=true   # inaczej CLI po cichu wisi, odpytując 169.254.169.254
export AWS_REGION=eu-central-1
aws configure sso --use-device-code --no-browser   # jednorazowo; start URL = https://d-….awsapps.com/start
export AWS_PROFILE=<profil>
aws sso login --use-device-code --no-browser       # gdy sesja wygaśnie
aws sts get-caller-identity
```

## Użycie

```sh
tofu init
tofu apply # ~15–20 min
$(tofu output -raw kubeconfig_command)
```

Repozytorium gitops musi się z tym zgadzać:
- `apps/` zawiera aplikacje ArgoCD, na gałęzi `main`, z finalizerem
  `resources-finalizer.argocd.argoproj.io`.
- Backend działa jako ServiceAccount `backend` w namespace `fileshare`, z adnotacją
  `eks.amazonaws.com/role-arn: <backend_role_arn>`.
- `bucket_name` trafia do ConfigMapy backendu.
- Ingress ma `ingressClassName: alb`.

Panel ArgoCD:

```sh
kubectl -n argocd port-forward svc/argocd-server 8080:443   # https://localhost:8080, użytkownik admin
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
```

## Sprawdzenie IRSA

```sh
kubectl create ns fileshare && kubectl -n fileshare create sa backend
kubectl -n fileshare annotate sa backend eks.amazonaws.com/role-arn=$(tofu output -raw backend_role_arn)
kubectl -n fileshare run irsa-test --rm -it --image=amazon/aws-cli --env BUCKET=$(tofu output -raw bucket_name) \
  --overrides='{"apiVersion":"v1","spec":{"serviceAccountName":"backend"}}' --command -- bash
# w środku: aws sts get-caller-identity              -> assumed-role/fileshare-backend/…
#           aws s3 cp /etc/hostname s3://$BUCKET/t   -> działa
#           aws s3 ls s3://$BUCKET                   -> AccessDenied (brak ListBucket, tak ma być)
kubectl delete ns fileshare
```

## Gdzie szukać zasobów

- `tofu state list` i `tofu state show <adres>` podają dokładne ID i ARN-y.
- Wszystko, co tworzy tofu, ma tag `Project = fileshare`. Można to wyszukać w **Resource Groups
  & Tag Editor → Tag Editor**, region eu-central-1 plus Global.
- ALB nie ma w state tofu. Tworzy go LB controller i ma tag `elbv2.k8s.aws/cluster = fileshare`.
- Provider OIDC dla IRSA jest w **IAM → Identity providers**. Lista *OIDC identity providers*
  w konsoli EKS to inna funkcja (zewnętrzne logowanie do kubectl) i zostaje pusta.

## Koszty

Dla eu-central-1:

| Pozycja | Za godzinę |
|---|---|
| Control plane EKS | $0.100 |
| 2× t3.medium | $0.096 |
| NAT gateway | $0.052 |
| ALB (gdy istnieje Ingress) | ~$0.035 |
| Publiczne IPv4, EBS, KMS | ~$0.021 |
| **Razem** | **≈ $0.30/h** (~$7.30/dzień, ~$220/miesiąc) |

## Usuwanie

Dopóki w klastrze nie ma Ingressu, wystarczy samo `tofu destroy`. Kiedy repozytorium gitops
utworzy Ingress (a LB controller ALB), trzeba najpierw usunąć root app:

```sh
kubectl -n argocd delete application root   # kaskadowo usuwa aplikacje i ich zasoby, w tym Ingress
aws elbv2 describe-load-balancers --query 'LoadBalancers[].LoadBalancerName'   # czekać, aż zniknie k8s-fileshar-…
kubectl get pv   # poczekać też, aż zniknie dysk Valkey, inaczej zostanie w AWS
tofu destroy
```

Samo usunięcie Ingressu nie wystarczy, bo ArgoCD (`selfHeal`) od razu go odtworzy. Bez tego kroku
`tofu destroy` odinstaluje LB controller, zanim ten zdąży skasować ALB, a osierocony ALB blokuje
usunięcie VPC. Aplikacje w `apps/` repozytorium gitops też muszą mieć finalizer
`resources-finalizer.argocd.argoproj.io`, żeby kaskada sięgała ich zasobów.
