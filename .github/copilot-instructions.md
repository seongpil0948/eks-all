# TheShop EKS Copilot Instructions

EKS 클러스터 설정 프로젝트 - Cilium CNI, Gateway API, Karpenter, Observability 통합

## Architecture Overview

```
Internet → NLB (AWS LBC) → Cilium Gateway → HTTPRoute → Services
                              ↓
         Karpenter ←→ EC2 Fleet (Spot/On-Demand) ←→ Cilium DaemonSet
                              ↓                         ↓
                    Pod Identity → AWS APIs      Hubble (Observability)
                              ↓
              CloudWatch Agent + Fluent Bit → CloudWatch Logs/Metrics
```

**핵심 구성요소:**
- **Cilium**: CNI + Gateway API controller + Hubble (네트워크 가시성)
- **AWS Load Balancer Controller**: NLB 프로비저닝 (Gateway annotations 기반)
- **Karpenter**: Spot/On-Demand 노드 자동 프로비저닝
- **Pod Identity**: IRSA 대체 IAM 인증 방식
- **External DNS**: Route53 자동 DNS 레코드 관리
- **CloudWatch Observability**: 로그/메트릭 수집 (Fluent Bit + CloudWatch Agent)

**클러스터 정보:**
- **Name**: `theshop-eks-general`
- **Region**: `ap-northeast-2`
- **K8s Version**: `1.34`
- **Cilium Version**: `1.19.0-pre.3`
- **Karpenter Version**: `1.8.3`

## Project Structure

```
config/                    # EKS 클러스터 및 Karpenter 설정
  eks.yaml                 # eksctl 클러스터 정의 (v1.34)
  karpenter-nodepool.yaml  # NodePool + EC2NodeClass
  nodegroup.yaml           # 관리형 노드그룹 (선택)
  storage-class.yaml       # EBS StorageClass
iam/                       # IAM 정책 및 Trust Policy
  pod-identity-trust.json  # Pod Identity용 (모든 서비스 공용)
  karpenter-*.json         # Karpenter IAM 설정
  external-dns-policy.json # External DNS Route53 권한
values/                    # Helm values
  external-dns.yaml        # External DNS 설정
  karpenter.yaml           # Karpenter Helm values
service/                   # Kubernetes 리소스
  common/                  # GatewayClass, Gateway, Namespace
    00_gatewayclass.yaml
    01_gw.yaml             # Main Gateway (NLB + TLS)
    02_ns.yaml
  click/                   # 서비스별 (Service, HTTPRoute)
  kube-system/             # 시스템 HTTPRoute
    05_hubble-route.yaml   # Hubble UI 라우팅
  sample/                  # 샘플 리소스
scripts/                   # 설치 자동화
  setup-karpenter.sh       # Karpenter 전체 설정
  portforward-hubble.sh    # Hubble UI 포트포워딩
  helm/upgrade/            # Helm 업그레이드 스크립트
    cilium.sh              # Cilium + Hubble
    external-dns.sh
    karpenter.sh
docs/                      # 상세 가이드
  01-pod-identity.md
  02-external-dns.md
  03-gateway-tls.md
  04-karpenter.md
```

## Critical Patterns

### Gateway + NLB 연동 (반드시 준수)

```yaml
# service/common/01_gw.yaml 참고
spec:
  infrastructure:
    annotations:
      # CRITICAL: instance 타입 필수 (ip 사용 시 Target Group 비어있음)
      service.beta.kubernetes.io/aws-load-balancer-nlb-target-type: "instance"
      service.beta.kubernetes.io/aws-load-balancer-type: "external"
      service.beta.kubernetes.io/aws-load-balancer-scheme: "internet-facing"
      # ACM 인증서 (TLS 종료)
      service.beta.kubernetes.io/aws-load-balancer-ssl-cert: "<ACM_ARN>"
      service.beta.kubernetes.io/aws-load-balancer-ssl-ports: "443"
```
- Cilium Gateway는 EndpointSlice에 가상 IP(192.192.192.192) 반환 → `ip` 모드 미작동
- annotations는 `spec.infrastructure.annotations`에 배치 (metadata 아님)
- TLS: NLB에서 종료 (ACM), Gateway 리스너는 HTTP로 수신

### Karpenter + Cilium 통합

```yaml
# config/karpenter-nodepool.yaml - 필수 startupTaints
startupTaints:
  - key: node.cilium.io/agent-not-ready
    value: "true"
    effect: NoExecute
```
- Cilium DaemonSet이 노드 초기화 완료 후 taint 제거
- 이 설정 없으면 Pod가 네트워크 없이 스케줄링됨
- NodePool 타입: `spot-general` (일반), `on-demand-system` (시스템)

### Pod Identity 패턴

```bash
# 모든 Pod Identity 설정 시 동일한 Trust Policy 사용
aws iam create-role --assume-role-policy-document file://iam/pod-identity-trust.json
eksctl create podidentityassociation --service-account-name <sa-name> --role-arn <role-arn>
```

### HTTPRoute 패턴

```yaml
# 새 서비스 추가 시 HTTPRoute 구조
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: <service>-route
  namespace: <namespace>
spec:
  parentRefs:
    - name: main-gateway
      namespace: default
  hostnames:
    - <subdomain>.dwoong.com
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /
      backendRefs:
        - name: <service>
          port: 80
```

## Key Commands

```bash
# 환경 변수 (.envrc 자동 로드 - direnv)
export CLUSTER_NAME="theshop-eks-general"
export AWS_REGION="ap-northeast-2"
export KARPENTER_VERSION="1.8.3"

# 클러스터 생성
eksctl create cluster -f config/eks.yaml

# Karpenter 전체 설정 (IAM, 태깅, Pod Identity)
./scripts/setup-karpenter.sh

# Cilium 업그레이드 (Hubble 포함)
./scripts/helm/upgrade/cilium.sh

# Gateway 외부 주소 확인
kubectl get gateway main-gateway -o jsonpath='{.status.addresses[0].value}'

# Hubble UI 접속 (로컬)
./scripts/portforward-hubble.sh  # 또는 hubble.dwoong.com
```

## Debugging

```bash
# NLB Target Group 문제
kubectl get targetgroupbinding -A
aws elbv2 describe-target-health --target-group-arn <ARN>

# Karpenter 노드 프로비저닝
kubectl logs -n kube-system -l app.kubernetes.io/name=karpenter -f
kubectl get nodeclaims

# Cilium 초기화 상태
kubectl describe node <node> | grep -A5 Taints
kubectl get pods -n kube-system -l app.kubernetes.io/name=cilium-agent

# Hubble 네트워크 플로우 관찰
hubble observe --namespace <ns> --follow

# Gateway/HTTPRoute 상태
kubectl get gateway,httproute -A
kubectl describe gateway main-gateway

# External DNS 로그
kubectl logs -n kube-system -l app.kubernetes.io/name=external-dns -f
```

## Installed Components

| Component | Namespace | Purpose |
|-----------|-----------|---------|
| Cilium | kube-system | CNI, Gateway API, kube-proxy 대체 |
| Cilium Envoy | kube-system | L7 프록시 (Gateway 트래픽 처리) |
| Hubble | kube-system | 네트워크 가시성 (Relay + UI) |
| AWS LB Controller | kube-system | NLB/ALB 프로비저닝 |
| Karpenter | kube-system | 노드 자동 스케일링 |
| External DNS | kube-system | Route53 DNS 자동화 |
| EBS CSI Driver | kube-system | EBS 볼륨 관리 |
| CoreDNS | kube-system | 클러스터 DNS |
| CloudWatch Agent | amazon-cloudwatch | 메트릭 수집 |
| Fluent Bit | amazon-cloudwatch | 로그 수집 |
| **Argo CD** | argocd | GitOps CD, Application 관리 |
| **Argo CD Image Updater** | argocd | ECR 이미지 감지 + Chart Repo에 Git 커밋 |
| **GitLab CE** | gitlab | Git 저장소 + CI (Runner) |
| GitLab Runner | gitlab | CI/CD Job 실행 |
| MinIO | gitlab | GitLab Object Storage |
| Prometheus | gitlab | 메트릭 → AMP Remote Write |

## GitOps CI/CD 흐름

```
┌─────────────────────────────────────────────────────────────────────────────┐
│                           GitOps Architecture                                │
├─────────────────────────────────────────────────────────────────────────────┤
│                                                                              │
│   App Repo (소스코드)              Chart Repo (Helm)                        │
│   ┌──────────────────┐             ┌──────────────────┐                     │
│   │ demo-k8s/        │             │ demo-k8s-chart/  │                     │
│   │ demo-k8s-next/   │             │ values-dev.yaml  │                     │
│   │ .gitlab-ci.yml   │             │ values-prd.yaml  │                     │
│   └────────┬─────────┘             └────────▲─────────┘                     │
│            │                                │                                │
│            │ 1. Push                        │ 3. Git Commit (new tag)       │
│            ▼                                │                                │
│   ┌──────────────────┐             ┌────────┴─────────┐                     │
│   │ GitLab CI        │             │ Image Updater    │                     │
│   │ (Runner)         │             │ - ECR 모니터링    │                     │
│   │ test → build     │             │ - 새 태그 감지    │                     │
│   └────────┬─────────┘             └────────▲─────────┘                     │
│            │                                │                                │
│            │ 2. Push Image                  │                                │
│            ▼                                │                                │
│   ┌──────────────────┐                      │                                │
│   │ ECR              │──────────────────────┘                                │
│   │ k8s-backend:tag  │                                                       │
│   │ k8s-frontend:tag │                                                       │
│   └──────────────────┘                                                       │
│                                                                              │
│   Chart Repo                        EKS Cluster                              │
│   ┌──────────────────┐             ┌──────────────────┐                     │
│   │ .argocd-source-  │             │ Argo CD          │                     │
│   │ demo-k8s-dev.yaml│────────────▶│ - Sync to K8s    │                     │
│   │ (Image Updater   │ 4. Watch    │ - dev: 자동       │                     │
│   │  auto-commit)    │    Git      │ - prd: 수동       │                     │
│   └──────────────────┘             └──────────────────┘                     │
│                                                                              │
└─────────────────────────────────────────────────────────────────────────────┘
```

**흐름 요약:**
1. 개발자가 App Repo에 코드 푸시
2. GitLab CI가 빌드 후 ECR에 이미지 푸시
3. Image Updater가 ECR 새 태그 감지 → Chart Repo에 태그 커밋
4. Argo CD가 Chart Repo 변경 감지 → K8s에 동기화

## GitLab 배포 정보

```
https://gitlab.dwoong.com
https://argocd.dwoong.com (GitOps CD)
```

**AWS 리소스:**
- **RDS PostgreSQL**: `shop-general.cl8szcmimapy.ap-northeast-2.rds.amazonaws.com`
- **ElastiCache Serverless (Valkey)**: `shop-general-6aq3jw.serverless.apn2.cache.amazonaws.com:6379`
- **AMP Workspace**: `ws-5a7e8999-8f8e-4339-86ff-64c80c837502`

**주요 설정:**
- External PostgreSQL (RDS) + External Redis (ElastiCache Serverless)
- MinIO for Object Storage (S3 미사용)
- Gateway API로 트래픽 라우팅 (nginx-ingress 미사용)
- ACM + NLB에서 TLS 종료 (cert-manager 미사용)
- Prometheus → AMP Remote Write

**GitLab Helm Values 주의사항:**
```yaml
# ⚠️ Root level에 위치해야 함
installCertmanager: false     # (not certmanager.install)
gitlab-runner:                # (not gitlab.gitlab-runner)

# ⚠️ Redis TLS 설정
global:
  redis:
    scheme: rediss            # (not ssl: true)

# ⚠️ PostgreSQL Secret 키
global:
  psql:
    password:
      key: postgresql-password  # Secret 내 키 이름 (실제 비밀번호 아님)

# ⚠️ Prometheus ServiceAccount
# values.yaml: name: gitlab-prometheus
# 실제 생성되는 SA: gitlab-prometheus-server
# Pod Identity Association은 실제 이름 사용
```

**관련 문서:**
- `docs/05-gitlab-aws-resources.md`: AWS 리소스 생성 가이드
- `docs/06-gitlab-deployment.md`: 배포 절차
- `docs/07-gitlab-troubleshooting.md`: 문제 해결
- `docs/08-gitlab-helm-values.md`: Helm values 상세

## File Naming Convention

- `00_`, `01_`... 순서대로 적용 (의존성 순서)
- `*-policy.json`: IAM 권한 정책
- `*-trust.json`: IAM Trust Policy
- `karpenter-*.yaml`: Karpenter 관련 설정
