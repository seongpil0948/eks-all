# TheShop EKS Copilot Instructions

EKS 클러스터 설정 프로젝트 - Cilium CNI, Gateway API, Karpenter 통합

## Architecture Overview

```
Internet → NLB (AWS LBC) → Cilium Gateway → HTTPRoute → Services
                              ↓
         Karpenter ←→ EC2 Fleet (Spot/On-Demand) ←→ Cilium DaemonSet
                              ↓
                    Pod Identity → AWS APIs
```

**핵심 구성요소:**
- **Cilium**: CNI + Gateway API controller (`io.cilium/gateway-controller`)
- **AWS Load Balancer Controller**: NLB 프로비저닝 (Gateway annotations 기반)
- **Karpenter**: Spot/On-Demand 노드 자동 프로비저닝
- **Pod Identity**: IRSA 대체 IAM 인증 방식

## Project Structure

```
config/           # EKS 클러스터 및 Karpenter 설정
  eks.yaml        # eksctl 클러스터 정의
  karpenter-nodepool.yaml  # NodePool + EC2NodeClass
  infra/          # CloudFormation (SQS 등)
iam/              # IAM 정책 및 Trust Policy
  pod-identity-trust.json  # Pod Identity용 (모든 서비스 공용)
  karpenter-*.json
values/           # Helm values
service/          # Kubernetes 리소스
  common/         # GatewayClass, Gateway
  click/          # 서비스별 (Service, HTTPRoute)
scripts/          # 설치 자동화
docs/             # 상세 가이드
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
```
- Cilium Gateway는 EndpointSlice에 가상 IP(192.192.192.192) 반환 → `ip` 모드 미작동
- annotations는 `spec.infrastructure.annotations`에 배치 (metadata 아님)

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

### Pod Identity 패턴

```bash
# 모든 Pod Identity 설정 시 동일한 Trust Policy 사용
aws iam create-role --assume-role-policy-document file://iam/pod-identity-trust.json
eksctl create podidentityassociation --service-account-name <sa-name> --role-arn <role-arn>
```

## Key Commands

```bash
# 클러스터 생성
eksctl create cluster -f config/eks.yaml

# Karpenter 전체 설정 (IAM, 태깅, Pod Identity)
./scripts/setup-karpenter.sh

# Cilium 설치 (Gateway API 포함)
K8S_ENDPOINT=$(aws eks describe-cluster --name theshop-eks-general --query 'cluster.endpoint' --output text | sed 's|https://||')
helm upgrade --install cilium cilium/cilium --version 1.19.0-pre.3 \
  --namespace kube-system \
  --set eni.enabled=true --set ipam.mode=eni \
  --set gatewayAPI.enabled=true --set kubeProxyReplacement=true

# Gateway 외부 주소 확인
kubectl get gateway main-gateway -o jsonpath='{.status.addresses[0].value}'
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
```

## File Naming Convention

- `00_`, `01_`... 순서대로 적용 (의존성 순서)
- `*-policy.json`: IAM 권한 정책
- `*-trust.json`: IAM Trust Policy
- `karpenter-*.yaml`: Karpenter 관련 설정
