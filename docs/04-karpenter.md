# Karpenter 설정 가이드

Karpenter는 Kubernetes 클러스터의 자동 노드 프로비저닝 도구입니다. AWS Spot 인스턴스와 On-Demand 인스턴스를 유연하게 관리합니다.

- **공식 문서**: https://karpenter.sh/docs/getting-started/getting-started-with-karpenter/
- **CloudFormation 참조**: https://karpenter.sh/docs/reference/cloudformation/
- **현재 버전**: v1.8.3

## 아키텍처

```
Pod Scheduling Request
         ↓
    Karpenter Controller (Pod Identity)
         ↓
    EC2 Fleet API (Spot/On-Demand)
         ↓
    New Node Joins Cluster
         ↓
    Cilium DaemonSet Initializes (startupTaints 제거)
         ↓
    Pod Scheduled on Node
```

### Spot 인터럽션 처리

```
EC2 Spot Interruption (2분 전 알림)
         ↓
    EventBridge Rule (CloudFormation 생성)
         ↓
    SQS Queue (theshop-eks-general)
         ↓
    Karpenter Controller
         ↓
    Cordon + Drain Node → New Node Provisioned
```

## 파일 구조

```
theshop-eks/
├── iam/
│   └── pod-identity-trust.json           # Pod Identity Trust Policy (공용)
├── config/
│   ├── karpenter-nodepool.yaml           # NodePool + EC2NodeClass
│   └── infra/
│       └── karpenter-sqs.yaml.bak        # (참고용) 커스텀 SQS 템플릿
├── values/
│   └── karpenter.yaml                    # Helm values
└── scripts/
    └── setup-karpenter.sh                # 설치 자동화 (공식 CF 다운로드)
```

> **Note**: 공식 CloudFormation 템플릿은 스크립트 실행 시 자동으로 다운로드됩니다.
> - `KarpenterNodeRole-{cluster}`: 노드용 IAM Role
> - `KarpenterControllerPolicy-{cluster}`: Controller용 관리형 정책
> - SQS 큐 + EventBridge 규칙: Spot 인터럽션 처리

## 설치 절차

### 자동 설치 (권장)

```bash
# 1. 설치 스크립트 실행 (CloudFormation + IAM + 태깅 + Pod Identity)
chmod +x scripts/setup-karpenter.sh
./scripts/setup-karpenter.sh

# 2. Karpenter Helm 설치
helm registry logout public.ecr.aws

helm upgrade --install karpenter oci://public.ecr.aws/karpenter/karpenter \
  --version "1.8.3" \
  --namespace kube-system \
  --set "settings.clusterName=theshop-eks-general" \
  --set "settings.interruptionQueue=theshop-eks-general" \
  --set controller.resources.requests.cpu=1 \
  --set controller.resources.requests.memory=1Gi \
  --set controller.resources.limits.cpu=1 \
  --set controller.resources.limits.memory=1Gi \
  --wait

# 또는 values 파일 사용
helm upgrade --install karpenter oci://public.ecr.aws/karpenter/karpenter \
  --version "1.8.3" \
  --namespace kube-system \
  --values values/karpenter.yaml \
  --wait

# 3. NodePool 및 EC2NodeClass 적용
kubectl apply -f config/karpenter-nodepool.yaml

# 4. 확인
kubectl get nodepools
kubectl get ec2nodeclasses
```

### 수동 설치

#### 1. 공식 CloudFormation 템플릿 다운로드 및 배포

```bash
# 버전 설정
export KARPENTER_VERSION="1.8.3"
export CLUSTER_NAME="theshop-eks-general"

# 공식 템플릿 다운로드
curl -fsSL "https://raw.githubusercontent.com/aws/karpenter-provider-aws/v${KARPENTER_VERSION}/website/content/en/preview/getting-started/getting-started-with-karpenter/cloudformation.yaml" > /tmp/karpenter-cf.yaml

# CloudFormation 배포
aws cloudformation deploy \
  --stack-name "Karpenter-${CLUSTER_NAME}" \
  --template-file /tmp/karpenter-cf.yaml \
  --capabilities CAPABILITY_NAMED_IAM \
  --parameter-overrides "ClusterName=${CLUSTER_NAME}"
```

**CloudFormation이 생성하는 리소스:**
- `KarpenterNodeRole-{cluster}`: 노드에 부여되는 IAM Role (EKS Worker, CNI, ECR, SSM 정책 포함)
- `KarpenterControllerPolicy-{cluster}`: Controller가 사용하는 관리형 IAM Policy
- SQS 큐: `{cluster}` 이름으로 생성, Spot 인터럽션 이벤트 수신
- EventBridge 규칙: Spot 인터럽션, 상태 변경, Health 이벤트, Rebalance 권고

#### 2. Spot Service-Linked Role 생성

```bash
aws iam create-service-linked-role --aws-service-name spot.amazonaws.com
# 이미 존재하면 에러 발생 (무시 가능)
```

#### 3. Karpenter Controller Role 생성 (Pod Identity용)

```bash
# Controller Role 생성 (Pod Identity Trust Policy 사용)
aws iam create-role \
  --role-name "${CLUSTER_NAME}-karpenter" \
  --assume-role-policy-document file://iam/pod-identity-trust.json \
  --description "Karpenter Controller Role (Pod Identity)"

# CloudFormation이 생성한 정책 연결
aws iam attach-role-policy \
  --role-name "${CLUSTER_NAME}-karpenter" \
  --policy-arn "arn:aws:iam::725129837589:policy/KarpenterControllerPolicy-${CLUSTER_NAME}"
```

#### 4. 서브넷 및 보안 그룹 태깅

```bash
# 서브넷 태깅 (노드그룹에서 사용 중인 서브넷)
for NODEGROUP in $(aws eks list-nodegroups --cluster-name ${CLUSTER_NAME} --query 'nodegroups' --output text); do
  aws ec2 create-tags \
    --tags "Key=karpenter.sh/discovery,Value=${CLUSTER_NAME}" \
    --resources $(aws eks describe-nodegroup \
      --cluster-name ${CLUSTER_NAME} \
      --nodegroup-name "${NODEGROUP}" \
      --query 'nodegroup.subnets' --output text)
done

# 클러스터 보안 그룹 태깅
CLUSTER_SG=$(aws eks describe-cluster --name ${CLUSTER_NAME} \
  --query "cluster.resourcesVpcConfig.clusterSecurityGroupId" --output text)
aws ec2 create-tags --resources "${CLUSTER_SG}" \
  --tags "Key=karpenter.sh/discovery,Value=${CLUSTER_NAME}"
```

#### 5. EKS Access Entry 생성 (노드 역할 등록)

> ⚠️ `aws-auth` ConfigMap은 더 이상 권장되지 않습니다. EKS Access Entries를 사용하세요.

```bash
# Karpenter 노드용 Access Entry 생성 (EC2_LINUX 타입)
aws eks create-access-entry \
  --cluster-name ${CLUSTER_NAME} \
  --principal-arn "arn:aws:iam::725129837589:role/KarpenterNodeRole-${CLUSTER_NAME}" \
  --type EC2_LINUX

# 또는 eksctl 사용
eksctl create accessentry \
  --cluster ${CLUSTER_NAME} \
  --principal-arn "arn:aws:iam::725129837589:role/KarpenterNodeRole-${CLUSTER_NAME}" \
  --type EC2_LINUX
```

> **Note**: `EC2_LINUX` 타입은 자동으로 `system:bootstrappers`, `system:nodes` 그룹에 매핑됩니다.

#### 6. Pod Identity Association 생성

```bash
eksctl create podidentityassociation \
  --cluster ${CLUSTER_NAME} \
  --namespace kube-system \
  --service-account-name karpenter \
  --role-arn "arn:aws:iam::725129837589:role/${CLUSTER_NAME}-karpenter"
```

#### 7. Karpenter Helm 설치

```bash
helm registry logout public.ecr.aws

helm upgrade --install karpenter oci://public.ecr.aws/karpenter/karpenter \
  --version "${KARPENTER_VERSION}" \
  --namespace kube-system \
  --set "settings.clusterName=${CLUSTER_NAME}" \
  --set "settings.interruptionQueue=${CLUSTER_NAME}" \
  --set controller.resources.requests.cpu=1 \
  --set controller.resources.requests.memory=1Gi \
  --set controller.resources.limits.cpu=1 \
  --set controller.resources.limits.memory=1Gi \
  --wait
```

#### 8. NodePool 및 EC2NodeClass 적용

```bash
kubectl apply -f config/karpenter-nodepool.yaml
```

## NodePool 구성

### Spot General (기본 워크로드)

| 설정 | 값 |
|------|-----|
| Capacity Type | Spot |
| Instance Categories | c, m, r (5세대+) |
| Instance Sizes | medium, large, xlarge, 2xlarge |
| CPU Limit | 100 |
| Memory Limit | 200Gi |
| Consolidation | WhenEmptyOrUnderutilized |

### On-Demand System (시스템 워크로드)

| 설정 | 값 |
|------|-----|
| Capacity Type | On-Demand |
| Instance Categories | m, c (5세대+) |
| Instance Sizes | medium, large |
| CPU Limit | 20 |
| Memory Limit | 40Gi |
| Taint | CriticalAddonsOnly |

## 관리 노드 그룹에서 완전 마이그레이션

### 1단계: Karpenter 설치 및 검증

```bash
# Karpenter 상태 확인
kubectl get pods -n kube-system -l app.kubernetes.io/name=karpenter

# NodePool 확인
kubectl get nodepools
kubectl get ec2nodeclasses
```

### 2단계: 테스트 워크로드 배포

```bash
# 테스트 Deployment 배포
kubectl create deployment inflate --image=public.ecr.aws/eks-distro/kubernetes/pause:3.2
kubectl scale deployment inflate --replicas=5

# Karpenter가 노드를 프로비저닝하는지 확인
kubectl get nodes -w
kubectl logs -n kube-system -l app.kubernetes.io/name=karpenter -f
```

### 3단계: 관리 노드 그룹 Cordon

```bash
# ng-1 노드를 스케줄링 불가로 설정
kubectl cordon -l eks.amazonaws.com/nodegroup=ng-1

# 확인
kubectl get nodes
```

### 4단계: 워크로드 이동 대기

Karpenter가 Pending Pod를 감지하고 새 Spot 노드를 프로비저닝합니다.

```bash
# Pod 상태 모니터링
kubectl get pods -A -o wide --watch

# Karpenter 로그 확인
kubectl logs -n kube-system -l app.kubernetes.io/name=karpenter -f
```

### 5단계: 관리 노드 그룹 Drain

```bash
# 각 노드를 drain (DaemonSet 제외)
for NODE in $(kubectl get nodes -l eks.amazonaws.com/nodegroup=ng-1 -o name); do
  kubectl drain ${NODE} --ignore-daemonsets --delete-emptydir-data
done
```

### 6단계: 안정성 확인 (24-48시간)

- 모든 워크로드가 정상 실행 중인지 확인
- Spot 인터럽션 처리 테스트
- Karpenter consolidation 동작 확인

### 7단계: 관리 노드 그룹 삭제

```bash
# 최종 확인 후 삭제
eksctl delete nodegroup \
  --cluster theshop-eks-general \
  --name ng-1 \
  --region ap-northeast-2
```

## 모니터링 및 디버깅

### Karpenter 로그 확인

```bash
kubectl logs -n kube-system -l app.kubernetes.io/name=karpenter -f
```

### NodePool 상태 확인

```bash
kubectl describe nodepool spot-general
kubectl describe nodepool on-demand-system
```

### NodeClaim 확인 (프로비저닝된 노드)

```bash
kubectl get nodeclaims
kubectl describe nodeclaim <name>
```

### Spot 인터럽션 테스트

```bash
# SQS 큐 메시지 수 확인
aws sqs get-queue-attributes \
  --queue-url https://sqs.ap-northeast-2.amazonaws.com/725129837589/theshop-eks-general \
  --attribute-names ApproximateNumberOfMessages
```

## 문제 해결

### 노드가 프로비저닝되지 않음

1. **IAM 권한 확인**
   ```bash
   kubectl logs -n kube-system -l app.kubernetes.io/name=karpenter | grep -i error
   ```

2. **서브넷/보안 그룹 태그 확인**
   ```bash
   aws ec2 describe-subnets --filters "Name=tag:karpenter.sh/discovery,Values=theshop-eks-general"
   aws ec2 describe-security-groups --filters "Name=tag:karpenter.sh/discovery,Values=theshop-eks-general"
   ```

3. **NodePool 요구사항 확인**
   ```bash
   kubectl describe nodepool spot-general
   ```

### 노드가 클러스터에 조인하지 못함

1. **EKS Access Entry 확인**
   ```bash
   aws eks list-access-entries --cluster-name theshop-eks-general
   
   # 노드 역할의 Access Entry 상세 확인
   aws eks describe-access-entry \
     --cluster-name theshop-eks-general \
     --principal-arn arn:aws:iam::725129837589:role/KarpenterNodeRole-theshop-eks-general
   ```

2. **Node Role 확인**
   ```bash
   aws iam get-role --role-name KarpenterNodeRole-theshop-eks-general
   ```

3. **Access Entry가 없으면 생성**
   ```bash
   aws eks create-access-entry \
     --cluster-name theshop-eks-general \
     --principal-arn arn:aws:iam::725129837589:role/KarpenterNodeRole-theshop-eks-general \
     --type EC2_LINUX
   ```

### Cilium이 초기화되지 않음

Cilium DaemonSet이 새 노드에서 실행 중인지 확인:
```bash
kubectl get pods -n kube-system -l app.kubernetes.io/name=cilium-agent -o wide
```

`node.cilium.io/agent-not-ready` taint가 제거되었는지 확인:
```bash
kubectl describe node <node-name> | grep -A5 Taints
```

## 참고 자료

- [Karpenter 공식 문서](https://karpenter.sh/docs/)
- [Karpenter Getting Started](https://karpenter.sh/docs/getting-started/getting-started-with-karpenter/)
- [Karpenter Best Practices](https://aws.github.io/aws-eks-best-practices/karpenter/)
- [Spot Instance Advisor](https://aws.amazon.com/ec2/spot/instance-advisor/)
