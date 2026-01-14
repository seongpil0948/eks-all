# 신규 애플리케이션 온보딩 가이드

EKS 클러스터에 신규 애플리케이션을 배포하기 위한 전체 프로세스를 안내합니다.

## 목차

1. [개요](#1-개요)
2. [사전 요구사항](#2-사전-요구사항)
3. [AWS 리소스 생성](#3-aws-리소스-생성)
4. [Kubernetes 리소스 생성](#4-kubernetes-리소스-생성)
5. [GitLab 프로젝트 설정](#5-gitlab-프로젝트-설정)
6. [개발자 접근 권한 설정](#6-개발자-접근-권한-설정)
7. [검증 및 테스트](#7-검증-및-테스트)
8. [체크리스트](#8-체크리스트)

---

## 1. 개요

### 온보딩 아키텍처

```
┌─────────────────────────────────────────────────────────────────────────────┐
│                              신규 앱 온보딩 흐름                             │
├─────────────────────────────────────────────────────────────────────────────┤
│                                                                             │
│   1. AWS 리소스          2. K8s 리소스          3. GitLab 설정             │
│   ┌─────────────┐       ┌─────────────┐       ┌─────────────┐              │
│   │ ECR Repo    │       │ Namespace   │       │ CI Variables│              │
│   │ (backend/   │       │ (dev/prd)   │       │ Agent Token │              │
│   │  frontend)  │       ├─────────────┤       │ KUBE_CONTEXT│              │
│   ├─────────────┤       │ RBAC        │       └─────────────┘              │
│   │ IAM Role    │       │ (GitLab     │                                    │
│   │ (Pod Identity)│     │  Agent)     │       4. DNS (자동)                │
│   └─────────────┘       ├─────────────┤       ┌─────────────┐              │
│                         │ HTTPRoute   │◀──────│External DNS │              │
│                         │ (Gateway)   │       └─────────────┘              │
│                         └─────────────┘                                    │
│                                                                             │
└─────────────────────────────────────────────────────────────────────────────┘
```

### 표준 네이밍 규칙

| 리소스 | 패턴 | 예시 |
|--------|------|------|
| ECR Repository | `apps/<team>/<app>-<component>` | `apps/demo/k8s-backend` |
| Namespace (Dev) | `<app>-dev` | `demo-k8s-dev` |
| Namespace (Prod) | `<app>-prd` | `demo-k8s-prd` |
| Domain (Dev) | `<app>-dev.dwoong.com` | `demo-k8s-dev.dwoong.com` |
| Domain (Prod) | `<app>-prd.dwoong.com` | `demo-k8s-prd.dwoong.com` |
| Helm Release | `<app>[-env]` | `demo-k8s-dev`, `demo-k8s` |

---

## 2. 사전 요구사항

### 필요 정보 수집

| 항목 | 설명 | 예시 |
|------|------|------|
| 앱 이름 | 고유 식별자 (영문, 하이픈) | `demo-k8s` |
| 팀 이름 | ECR 그룹화용 | `demo` |
| 컴포넌트 | backend, frontend 등 | `backend`, `frontend` |
| 도메인 | 서브도메인 | `demo-k8s-dev`, `demo-k8s-prd` |
| GitLab 프로젝트 | 전체 경로 | `shop/k8s-fullstack` |

### 담당자 확인

| 역할 | 권한 | 담당 |
|------|------|------|
| AWS 관리자 | ECR, IAM 생성 | DevOps |
| K8s 관리자 | Namespace, RBAC 생성 | DevOps |
| GitLab 관리자 | CI Variables 설정 | DevOps |
| 개발 팀 | 코드 배포 | 개발팀 |

---

## 3. AWS 리소스 생성

### 3.1 ECR Repository 생성

```bash
# 변수 설정
APP_NAME="demo-k8s"
TEAM_NAME="demo"
AWS_REGION="ap-northeast-2"

# Backend Repository
aws ecr create-repository \
    --repository-name apps/${TEAM_NAME}/k8s-backend \
    --region ${AWS_REGION} \
    --image-scanning-configuration scanOnPush=true \
    --encryption-configuration encryptionType=AES256 \
    --tags Key=Application,Value=${APP_NAME} Key=Team,Value=${TEAM_NAME}

# Frontend Repository
aws ecr create-repository \
    --repository-name apps/${TEAM_NAME}/k8s-frontend \
    --region ${AWS_REGION} \
    --image-scanning-configuration scanOnPush=true \
    --encryption-configuration encryptionType=AES256 \
    --tags Key=Application,Value=${APP_NAME} Key=Team,Value=${TEAM_NAME}
```

### 3.2 ECR Lifecycle Policy (선택)

이미지 정리 정책 설정:

```bash
# Lifecycle Policy JSON
cat > /tmp/ecr-lifecycle-policy.json << 'EOF'
{
  "rules": [
    {
      "rulePriority": 1,
      "description": "Keep last 30 images",
      "selection": {
        "tagStatus": "any",
        "countType": "imageCountMoreThan",
        "countNumber": 30
      },
      "action": {
        "type": "expire"
      }
    }
  ]
}
EOF

# 정책 적용
aws ecr put-lifecycle-policy \
    --repository-name apps/${TEAM_NAME}/k8s-backend \
    --lifecycle-policy-text file:///tmp/ecr-lifecycle-policy.json \
    --region ${AWS_REGION}

aws ecr put-lifecycle-policy \
    --repository-name apps/${TEAM_NAME}/k8s-frontend \
    --lifecycle-policy-text file:///tmp/ecr-lifecycle-policy.json \
    --region ${AWS_REGION}
```

### 3.3 IAM Role (Pod Identity용 - 필요시)

앱이 AWS 서비스에 접근해야 하는 경우:

```bash
# Trust Policy
cat > /tmp/pod-identity-trust.json << 'EOF'
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {
        "Service": "pods.eks.amazonaws.com"
      },
      "Action": [
        "sts:AssumeRole",
        "sts:TagSession"
      ]
    }
  ]
}
EOF

# Role 생성
aws iam create-role \
    --role-name ${APP_NAME}-app-role \
    --assume-role-policy-document file:///tmp/pod-identity-trust.json \
    --description "${APP_NAME} application Pod Identity role"

# 필요한 정책 연결 (예: S3 접근)
# aws iam attach-role-policy --role-name ${APP_NAME}-app-role --policy-arn arn:aws:iam::aws:policy/AmazonS3ReadOnlyAccess
```

---

## 4. Kubernetes 리소스 생성

### 4.1 Namespace 생성

`service/<app-name>/` 디렉토리 생성:

```bash
mkdir -p service/${APP_NAME}
```

**00_ns-dev.yaml**:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: demo-k8s-dev
  labels:
    app.kubernetes.io/name: demo-k8s-dev
    app.kubernetes.io/description: "Demo K8s Development Environment"
    environment: development
    team: demo
```

**00_ns-prd.yaml**:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: demo-k8s-prd
  labels:
    app.kubernetes.io/name: demo-k8s-prd
    app.kubernetes.io/description: "Demo K8s Production Environment"
    environment: production
    team: demo
```

### 4.2 RBAC 생성 (GitLab Agent용)

> ⚠️ **GitLab Agent는 K8s ServiceAccount**이므로 EKS Access Entry 사용 불가.
> 반드시 K8s RBAC으로 권한 부여가 필요합니다.

**01_rbac.yaml**:

```yaml
# Development Namespace RBAC
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: gitlab-agent-helm-deploy
  namespace: demo-k8s-dev
rules:
  - apiGroups: [""]
    resources: ["pods", "pods/log", "services", "endpoints", "configmaps", "secrets", "serviceaccounts", "persistentvolumeclaims"]
    verbs: ["*"]
  - apiGroups: ["apps"]
    resources: ["deployments", "replicasets", "statefulsets"]
    verbs: ["*"]
  - apiGroups: ["autoscaling"]
    resources: ["horizontalpodautoscalers"]
    verbs: ["*"]
  - apiGroups: ["policy"]
    resources: ["poddisruptionbudgets"]
    verbs: ["*"]
  - apiGroups: ["gateway.networking.k8s.io"]
    resources: ["httproutes"]
    verbs: ["*"]
  - apiGroups: ["networking.k8s.io"]
    resources: ["ingresses"]
    verbs: ["*"]

---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: gitlab-agent-helm-deploy
  namespace: demo-k8s-dev
subjects:
  - kind: ServiceAccount
    name: theshop-eks-agent-gitlab-agent
    namespace: gitlab-agent
roleRef:
  kind: Role
  name: gitlab-agent-helm-deploy
  apiGroup: rbac.authorization.k8s.io

---
# Production Namespace RBAC (동일 구조, namespace만 변경)
# ... demo-k8s-prd
```

### 4.3 리소스 적용

```bash
kubectl apply -f service/${APP_NAME}/
```

### 4.4 Pod Identity Association (필요시)

```bash
CLUSTER_NAME="theshop-eks-general"
ACCOUNT_ID="725129837589"

eksctl create podidentityassociation \
    --cluster ${CLUSTER_NAME} \
    --namespace ${APP_NAME}-prd \
    --service-account-name ${APP_NAME} \
    --role-arn arn:aws:iam::${ACCOUNT_ID}:role/${APP_NAME}-app-role
```

---

## 5. GitLab 프로젝트 설정

### 5.1 KUBE_CONTEXT 설명

`KUBE_CONTEXT`는 GitLab Agent가 EKS 클러스터에 연결할 때 사용하는 **kubeconfig context 이름**입니다.

```
Format: <gitlab-project-path>:<agent-name>
예시:   shop/k8s-fullstack:theshop-eks-agent
```

**작동 방식**:

```
┌─────────────────────────────────────────────────────────────────────────┐
│                        CI Job 실행 환경                                 │
│                                                                         │
│  1. GitLab Runner가 Job 시작                                           │
│  2. $KUBECONFIG 환경변수 자동 설정 (Agent contexts 포함)                │
│  3. kubectl config use-context ${KUBE_CONTEXT} 실행                    │
│  4. Agent를 통해 EKS 클러스터에 명령 전달                               │
│                                                                         │
│  ┌───────────┐    ┌───────────┐    ┌───────────┐    ┌───────────┐     │
│  │ CI Job    │───▶│ GitLab    │───▶│ GitLab    │───▶│ EKS       │     │
│  │ (helm)    │    │ KAS       │    │ Agent     │    │ Cluster   │     │
│  └───────────┘    └───────────┘    └───────────┘    └───────────┘     │
│                     kas.dwoong.com   gitlab-agent ns                   │
└─────────────────────────────────────────────────────────────────────────┘
```

### 5.2 CI/CD Variables 설정

GitLab → Settings → CI/CD → Variables:

| Variable | Value | Protected | Masked |
|----------|-------|-----------|--------|
| `AWS_ACCOUNT_ID` | `725129837589` | ✓ | |
| `AWS_REGION` | `ap-northeast-2` | ✓ | |
| `CODEARTIFACT_REGION` | `ap-southeast-1` | ✓ | |
| `CODEARTIFACT_DOMAIN` | `shop` | ✓ | |
| `CODEARTIFACT_REPO` | `demo` | ✓ | |
| `KUBE_CONTEXT` | `shop/k8s-fullstack:theshop-eks-agent` | ✓ | |

### 5.3 Agent 설정 파일 생성

프로젝트 루트에 `.gitlab/agents/<agent-name>/config.yaml`:

```yaml
# .gitlab/agents/theshop-eks-agent/config.yaml
ci_access:
  projects:
    - id: shop/k8s-fullstack  # GitLab 프로젝트 경로
```

### 5.4 GitLab Agent 등록 (최초 1회)

Agent가 아직 없는 경우:

1. GitLab → Operate → Kubernetes clusters → Connect a cluster
2. Agent 이름: `theshop-eks-agent`
3. **Register** 클릭
4. Agent Token 복사
5. EKS 클러스터에 Agent 설치:

```bash
helm upgrade --install theshop-eks-agent gitlab/gitlab-agent \
    --namespace gitlab-agent \
    --create-namespace \
    --set config.token=<AGENT_TOKEN> \
    --set config.kasAddress=wss://kas.dwoong.com
```

---

## 6. 개발자 접근 권한 설정

### 6.1 GitLab 프로젝트 접근

| 역할 | GitLab Role | 권한 |
|------|-------------|------|
| 개발자 | Developer | Push, MR 생성, 파이프라인 보기 |
| 리드 개발자 | Maintainer | MR 승인, 환경 변수 보기 |
| DevOps | Owner | CI Variables 수정, Agent 관리 |

### 6.2 EKS 클러스터 접근 (직접 kubectl)

**EKS Access Entries + AmazonEKSViewPolicy** 방식을 사용합니다.

> ⚠️ `aws-auth` ConfigMap은 더 이상 사용하지 않습니다.

#### 개발자 등록 (AmazonEKSViewPolicy)

모든 개발자는 `AmazonEKSViewPolicy`로 읽기 권한을 부여받습니다:

```bash
# 1. Access Entry 생성 + ViewPolicy 연결 (eksctl)
eksctl create accessentry \
    --cluster theshop-eks-general \
    --principal-arn arn:aws:iam::725129837589:user/<username>

eksctl create accessentry \
    --cluster theshop-eks-general \
    --principal-arn arn:aws:iam::725129837589:user/<username> \
    --policy-arn arn:aws:eks::aws:cluster-access-policy/AmazonEKSViewPolicy \
    --access-scope type=namespace,namespaces=demo-k8s-dev,demo-k8s-prd

# 또는 AWS CLI 사용
aws eks create-access-entry \
    --cluster-name theshop-eks-general \
    --principal-arn arn:aws:iam::725129837589:user/<username> \
    --type STANDARD

aws eks associate-access-policy \
    --cluster-name theshop-eks-general \
    --principal-arn arn:aws:iam::725129837589:user/<username> \
    --policy-arn arn:aws:eks::aws:cluster-access-policy/AmazonEKSViewPolicy \
    --access-scope type=namespace,namespaces=demo-k8s-dev,demo-k8s-prd

# 2. 개발자 kubeconfig 설정
aws eks update-kubeconfig --region ap-northeast-2 --name theshop-eks-general
```

#### Access Policy 권한 비교

| Policy | 권한 | 사용 대상 |
|--------|------|----------|
| `AmazonEKSViewPolicy` | 읽기 전용 (get, list, watch) | **개발자 (기본)** |
| `AmazonEKSEditPolicy` | 편집 (secrets 포함) | 리드 개발자 |
| `AmazonEKSAdminPolicy` | 관리자 (RBAC 제외) | DevOps |
| `AmazonEKSClusterAdminPolicy` | 전체 관리자 | 클러스터 관리자 |

> **Note**: `AmazonEKSViewPolicy`는 `pods/exec`, `pods/portforward`를 포함하지 않습니다.
> 디버깅이 필요한 경우 `AmazonEKSEditPolicy`로 업그레이드하거나 K8s RBAC을 추가합니다.

#### Access Entry 관리 명령어

```bash
# Access Entry 목록 조회
aws eks list-access-entries --cluster-name theshop-eks-general

# Access Entry 상세 조회
aws eks describe-access-entry \
    --cluster-name theshop-eks-general \
    --principal-arn arn:aws:iam::725129837589:user/<username>

# 연결된 Policy 조회
aws eks list-associated-access-policies \
    --cluster-name theshop-eks-general \
    --principal-arn arn:aws:iam::725129837589:user/<username>

# Access Entry 삭제
aws eks delete-access-entry \
    --cluster-name theshop-eks-general \
    --principal-arn arn:aws:iam::725129837589:user/<username>
```

**참고 문서**: [EKS Access Entries](https://docs.aws.amazon.com/eks/latest/userguide/access-entries.html)

---

## 7. 검증 및 테스트

### 7.1 ECR 접근 테스트

```bash
# ECR 로그인
aws ecr get-login-password --region ap-northeast-2 | \
    docker login --username AWS --password-stdin \
    725129837589.dkr.ecr.ap-northeast-2.amazonaws.com

# Repository 확인
aws ecr describe-repositories --repository-names apps/demo/k8s-backend --region ap-northeast-2
```

### 7.2 Namespace 확인

```bash
kubectl get namespace demo-k8s-dev demo-k8s-prd

# RBAC 확인
kubectl get role,rolebinding -n demo-k8s-dev
```

### 7.3 GitLab Agent 연결 테스트

```bash
# Agent Pod 상태
kubectl get pods -n gitlab-agent -l app=gitlab-agent

# Agent 로그
kubectl logs -n gitlab-agent -l app=gitlab-agent --tail=50
```

### 7.4 파이프라인 테스트

1. 간단한 MR 생성 (README 수정)
2. CI 파이프라인 확인
3. Deploy Job 실행 (dev)
4. 배포 확인:

```bash
kubectl get pods -n demo-k8s-dev
curl https://demo-k8s-dev.dwoong.com/api/health
```

---

## 8. 체크리스트

### AWS 리소스

- [ ] ECR Repository 생성 (backend)
- [ ] ECR Repository 생성 (frontend)
- [ ] ECR Lifecycle Policy 설정
- [ ] IAM Role 생성 (필요시)

### Kubernetes 리소스

- [ ] Namespace 생성 (dev)
- [ ] Namespace 생성 (prd)
- [ ] GitLab Agent RBAC 생성 (dev)
- [ ] GitLab Agent RBAC 생성 (prd)
- [ ] Pod Identity Association (필요시)

### GitLab 설정

- [ ] 프로젝트 멤버 추가
- [ ] CI/CD Variables 설정
- [ ] Agent config.yaml에 프로젝트 추가
- [ ] Agent 등록 (최초)

### 개발자 접근

- [ ] GitLab 프로젝트 접근 권한
- [ ] EKS Access Entry + AmazonEKSViewPolicy

### 검증

- [ ] ECR push 테스트
- [ ] CI 파이프라인 테스트
- [ ] Dev 배포 테스트
- [ ] 도메인 접근 테스트

---

## 참고 자료

- [GitLab Agent for Kubernetes](https://docs.gitlab.com/ee/user/clusters/agent/)
- [EKS Pod Identity](https://docs.aws.amazon.com/eks/latest/userguide/pod-identities.html)
- [Kubernetes RBAC](https://kubernetes.io/docs/reference/access-authn-authz/rbac/)
- [External DNS](https://github.com/kubernetes-sigs/external-dns)
