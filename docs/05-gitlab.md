제공해주신 4개의 문서(`values.yaml` 가이드, 배포 가이드, 422 에러 해결, 트러블슈팅)를 바탕으로 **GitLab on EKS 배포 및 운영을 위한 통합 마스터 가이드**를 작성했습니다.

모든 설정과 절차, 그리고 발생 가능한 문제의 해결책을 논리적인 순서로 정리했습니다.

---

# GitLab on EKS 배포 및 운영 통합 가이드

이 문서는 AWS EKS 클러스터 위에 GitLab CE(Community Edition)를 배포하기 위한 전체 절차, 설정, 그리고 문제 해결 방법을 다룹니다.

## 1. 아키텍처 및 버전 정보

이 프로젝트는 **Cloud Native** 방식으로 GitLab을 구성하며, 주요 데이터 저장소를 AWS 관리형 서비스로 분리하여 안정성을 확보합니다.

| 구성요소 | 버전/설정 | 상세 내용 |
| --- | --- | --- |
| **GitLab** | 18.7.1 | Chart v9.7.1, Community Edition |
| **PostgreSQL** | RDS (External) | PostgreSQL 14+, Multi-AZ |
| **Redis** | ElastiCache (External) | Serverless (Valkey 8), TLS 필수 |
| **Object Storage** | MinIO (In-cluster) | EBS 50Gi 기반 |
| **Ingress** | Gateway API | Cilium Gateway + AWS NLB |
| **Monitoring** | AWS AMP | Prometheus Remote Write 연동 |
| **TLS** | ACM | AWS NLB에서 TLS 종료 |

---

## 2. 사전 요구사항 및 준비

배포를 시작하기 전에 다음 리소스가 준비되어 있어야 합니다.

1. **AWS 리소스**: RDS(PostgreSQL), ElastiCache(Serverless), AMP Workspace
2. **도구**: `kubectl`, `helm` (v3+), `aws-cli`, `eksctl`
3. **Namespace 생성**:
```bash
kubectl create namespace gitlab

```



### 2.1 Kubernetes Secrets 생성 (PostgreSQL)

RDS 접속을 위한 비밀번호를 Secret으로 생성합니다.

```bash
kubectl create secret generic gitlab-postgresql-password \
  --namespace gitlab \
  --from-literal=postgresql-password='TheShop123!@#'

```

> ⚠️ **주의**: `--from-literal`의 키 이름은 반드시 `postgresql-password`여야 합니다. (`values.yaml` 설정과 일치)

### 2.2 IAM Role 및 Pod Identity 설정 (Prometheus AMP)

Prometheus가 AMP로 메트릭을 전송하기 위해 필요한 권한을 설정합니다.

```bash
# 1. IAM Role 생성 및 Policy 연결 (사전에 신뢰 관계 및 정책 파일 준비 필요)
aws iam create-role --role-name gitlab-prometheus-amp-role ...

# 2. Pod Identity Association 생성
# ⚠️ 중요: ServiceAccount 이름은 반드시 "gitlab-prometheus-server"여야 함
eksctl create podidentityassociation \
  --cluster theshop-eks-general \
  --namespace gitlab \
  --service-account-name gitlab-prometheus-server \
  --role-arn arn:aws:iam::<ACCOUNT_ID>:role/gitlab-prometheus-amp-role

```

---

## 3. Helm Values 설정 (`values/gitlab.yaml`)

이 설정 파일은 외부 DB/Redis 연결, AMP 연동, 그리고 **422 로그인 에러 방지 설정**을 포함합니다.

```yaml
global:
  edition: ce
  gitlabVersion: "18.7.1"
  
  hosts:
    domain: dwoong.com
    https: true
    gitlab: { name: gitlab.dwoong.com }
    kas: { name: kas.dwoong.com }
    ssh: ssh.gitlab.dwoong.com

  # 1. External PostgreSQL (RDS)
  psql:
    host: shop-general.cl8szcmimapy.ap-northeast-2.rds.amazonaws.com
    port: 5432
    database: gitlab
    username: gitlab
    password:
      secret: gitlab-postgresql-password
      key: postgresql-password

  # 2. External Redis (ElastiCache Serverless)
  redis:
    host: "shop-general-6aq3jw.serverless.apn2.cache.amazonaws.com"
    port: 6379
    auth: { enabled: false }
    scheme: rediss            # ⚠️ TLS 필수 (ssl: true 아님)

  # 3. MinIO (Object Storage)
  minio:
    enabled: true

  # 4. Ingress 비활성화 (Gateway API 사용)
  ingress:
    enabled: false
    configureCertmanager: false

  # 5. 불필요 기능 비활성화
  registry: { enabled: false }
  appConfig:
    packages: { enabled: false }
    dependencyProxy: { enabled: false }

# 컴포넌트별 설정
postgresql: { install: false }
redis: { install: false }
nginx-ingress: { enabled: false }
installCertmanager: false    # ⚠️ Root level 위치

# MinIO 설정
minio:
  install: true
  persistence:
    enabled: true
    size: 50Gi
    storageClass: gp3

# GitLab Webservice (Workhorse 설정 포함)
gitlab:
  webservice:
    workhorse:
      # ⚠️ 422 에러 방지를 위한 신뢰할 수 있는 CIDR 설정
      trustedCIDRsForXForwardedFor:
        - "10.0.0.0/8"       # VPC
        - "100.64.0.0/10"    # Pods
        - "127.0.0.1/32"
      trustedCIDRsForPropagation:
        - "10.0.0.0/8"
        - "100.64.0.0/10"
        - "127.0.0.1/32"
  
  # SSH LoadBalancer
  gitlab-shell:
    enabled: true
    service:
      type: LoadBalancer
      annotations:
        service.beta.kubernetes.io/aws-load-balancer-type: "external"
        service.beta.kubernetes.io/aws-load-balancer-nlb-target-type: "instance"
        service.beta.kubernetes.io/aws-load-balancer-scheme: "internet-facing"

# Prometheus (AMP Remote Write)
prometheus:
  install: true
  server:
    serviceAccount:
      create: true
      name: gitlab-prometheus   # 실제 생성되는 이름: gitlab-prometheus-server
    remoteWrite:
      - url: "https://aps-workspaces.ap-northeast-2.amazonaws.com/workspaces/ws-xxx/api/v1/remote_write"
        sigv4:
          region: ap-northeast-2
    retention: "6h"
    persistentVolume: { size: 10Gi }

# GitLab Runner
gitlab-runner:
  install: true
  rbac: { create: true }
  runners:
    privileged: false
    config: |
      [[runners]]
        executor = "kubernetes"
        [runners.kubernetes]
          namespace = "gitlab"
          image = "alpine:latest"

```

---

## 4. 배포 실행

### 4.1 Helm 차트 설치

```bash
helm repo add gitlab https://charts.gitlab.io/
helm repo update

helm upgrade --install gitlab gitlab/gitlab \
  --namespace gitlab \
  --version 9.7.1 \
  --values values/gitlab.yaml \
  --timeout 20m \
  --wait

```

### 4.2 HTTPRoute 적용 (Gateway API)

NLB에서 TLS가 종료되므로, **Cilium Gateway에서 `X-Forwarded-Proto: https` 헤더를 강제로 추가**해야 로그인 시 422 에러를 방지할 수 있습니다.

**`service/gitlab/05_webservice-route.yaml`**:

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: gitlab-webservice-route
  namespace: gitlab
spec:
  parentRefs:
    - name: main-gateway
      namespace: default
  hostnames:
    - gitlab.dwoong.com
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /
      # ⚠️ 핵심: CSRF 검증 통과를 위한 헤더 조작
      filters:
        - type: RequestHeaderModifier
          requestHeaderModifier:
            set:
              - name: X-Forwarded-Proto
                value: https
              - name: X-Forwarded-Ssl
                value: "on"
      backendRefs:
        - name: gitlab-webservice-default
          port: 8181

```

```bash
# HTTPRoute 적용
kubectl apply -f service/gitlab/

```

---

## 5. 배포 확인

1. **Pod 상태 확인**: 모든 Pod가 `Running` 또는 `Completed`인지 확인합니다.
```bash
kubectl get pods -n gitlab

```


* 특히 `migrations` job이 `Completed` 상태여야 합니다.


2. **DNS 설정**: `gitlab.dwoong.com`이 Gateway NLB 주소를 가리키는지 확인합니다.
3. **접속 테스트**:
* **URL**: `https://gitlab.dwoong.com`
* **ID**: `root`
* **Password 확인**:
```bash
kubectl get secret -n gitlab gitlab-gitlab-initial-root-password \
  -o jsonpath='{.data.password}' | base64 -d; echo

```





---

## 6. 트러블슈팅 가이드

### 6.1 로그인 시 422 "The change you requested was rejected" 에러

* **원인**: NLB TLS 종료 후 GitLab으로 HTTP 트래픽이 전달될 때, `X-Forwarded-Proto` 헤더가 없어 GitLab이 HTTP로 인식하고 CSRF 토큰을 거부함.
* **해결**:
1. 위 **4.2 HTTPRoute** 단계의 `RequestHeaderModifier` 필터가 적용되었는지 확인.
2. `values.yaml`의 `trustedCIDRs` 설정 확인.
3. 브라우저 쿠키 삭제 후 재시도.



### 6.2 Migrations 실패 - OpenSSL::Cipher::CipherError

* **원인**: 이전 설치 시 사용된 Rails Secret 키와 현재 키가 달라 DB 데이터를 복호화하지 못함.
* **해결**: DB를 초기화해야 합니다.
```bash
# 1. PostgreSQL DB 초기화 (RDS 마스터 계정 필요)
kubectl exec -n gitlab deploy/gitlab-toolbox -- bash -c \
  'PGPASSWORD="<MASTER_PWD>" psql -h <RDS_ENDPOINT> -U shop_admin -d postgres -c "DROP DATABASE gitlab; CREATE DATABASE gitlab OWNER gitlab;"'

# 2. Extensions 재설치
kubectl exec -n gitlab deploy/gitlab-toolbox -- bash -c \
  'PGPASSWORD="<MASTER_PWD>" psql -h <RDS_ENDPOINT> -U shop_admin -d gitlab -c "CREATE EXTENSION IF NOT EXISTS pg_trgm; CREATE EXTENSION IF NOT EXISTS btree_gist;"'

# 3. Migrations Pod 재시작
kubectl delete pod -n gitlab -l app=migrations

```



### 6.3 Prometheus 에러 - "no EC2 IMDS role found"

* **원인**: Pod Identity Association이 실제 생성된 ServiceAccount 이름과 매핑되지 않음.
* **해결**:
1. 실제 SA 이름 확인: `gitlab-prometheus-server`
2. Pod Identity Association을 `gitlab-prometheus-server` 이름으로 재생성.
3. Prometheus Pod 재시작.



### 6.4 Redis 연결 실패

* **증상**: `Error connecting to Redis`
* **해결**:
1. `values.yaml`에서 `scheme: rediss` (TLS) 사용 확인. (`ssl: true` 사용 금지)
2. ElastiCache와 EKS가 동일 VPC인지 확인.
3. Security Group 6379 포트 허용 확인.



### 6.5 Helm Schema 에러

* **증상**: `values don't meet the specifications of the schema`
* **해결**:
* Default values 확인 [Helm Gitlab](https://artifacthub.io/packages/helm/gitlab/gitlab?modal=values)
* `certmanager` 관련 설정은 `installCertmanager: false` (Root level) 사용.
* `gitlab-runner` 설정도 Root level에 위치해야 함 (`gitlab:` 하위 아님).