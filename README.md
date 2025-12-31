# TheShop EKS Cluster

EKS 클러스터에서 Cilium CNI와 Gateway API를 활용한 서비스 라우팅 설정 가이드입니다.

## Prerequisites

- AWS CLI configured
- eksctl
- kubectl
- Helm

## 1. EKS 클러스터 생성

```bash
# 클러스터 생성
eksctl create cluster -f config/eks.yaml

# kubeconfig 업데이트
aws eks update-kubeconfig --region ap-northeast-2 --name theshop-eks-general
```

## 2. Gateway API CRD 설치

```bash
kubectl apply --server-side -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.2.0/standard-install.yaml
```

## 3. Cilium 설치 (with Gateway API)

```bash
# K8S API 서버 엔드포인트 확인
K8S_ENDPOINT=$(aws eks describe-cluster --name theshop-eks-general --query 'cluster.endpoint' --output text | sed 's|https://||')

helm upgrade --install cilium cilium/cilium --version 1.19.0-pre.3 \
  --namespace kube-system \
  --set eni.enabled=true \
  --set ipam.mode=eni \
  --set egressMasqueradeInterfaces=eth+ \
  --set routingMode=native \
  --set gatewayAPI.enabled=true \
  --set kubeProxyReplacement=true \
  --set k8sServiceHost=${K8S_ENDPOINT} \
  --set k8sServicePort=443
```

## 4. AWS Load Balancer Controller 설치

### 4.1 IAM OIDC Provider 생성

```bash
eksctl utils associate-iam-oidc-provider \
  --region ap-northeast-2 \
  --cluster theshop-eks-general \
  --approve
```

### 4.2 IAM Policy 생성

```bash
# IAM Policy 다운로드 (이미 있으면 skip)
curl -O https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/v2.14.1/docs/install/iam_policy.json

# Policy 생성
aws iam create-policy \
  --policy-name AWSLoadBalancerControllerIAMPolicy \
  --policy-document file://iam_policy.json
```

### 4.3 IAM Service Account 생성

```bash
AWS_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)

eksctl create iamserviceaccount \
  --cluster=theshop-eks-general \
  --namespace=kube-system \
  --name=aws-load-balancer-controller \
  --attach-policy-arn=arn:aws:iam::${AWS_ACCOUNT_ID}:policy/AWSLoadBalancerControllerIAMPolicy \
  --override-existing-serviceaccounts \
  --region ap-northeast-2 \
  --approve
```

### 4.4 AWS Load Balancer Controller Helm 설치

```bash
# Helm repo 추가
helm repo add eks https://aws.github.io/eks-charts
helm repo update eks

# VPC ID 확인
VPC_ID=$(aws ec2 describe-vpcs \
  --filters "Name=tag:eksctl.cluster.k8s.io/v1alpha1/cluster-name,Values=theshop-eks-general" \
  --query "Vpcs[0].VpcId" --output text)

# Controller 설치
helm install aws-load-balancer-controller eks/aws-load-balancer-controller \
  -n kube-system \
  --set clusterName=theshop-eks-general \
  --set serviceAccount.create=false \
  --set serviceAccount.name=aws-load-balancer-controller \
  --set region=ap-northeast-2 \
  --set vpcId=${VPC_ID}
```

## 5. Gateway 및 서비스 배포

### 5.1 GatewayClass 생성

```bash
kubectl apply -f service/common/00_gatewayclass.yaml
```

### 5.2 Gateway 생성

```bash
kubectl apply -f service/common/01_gw.yaml
```

### 5.3 서비스 및 HTTPRoute 배포

```bash
# ClickHouse 배포 (테스트용)
kubectl apply -f service/click/01_svc_test.yaml

# HTTPRoute 배포
kubectl apply -f service/click/05_route.yaml
```

## 6. 외부 접근 확인

```bash
# Gateway 주소 확인
NLB_DNS=$(kubectl get gateway main-gateway -n default -o jsonpath='{.status.addresses[0].value}')
echo "NLB DNS: ${NLB_DNS}"

# Health Check
curl "http://${NLB_DNS}/ping"

# ClickHouse Query (인증 필요)
curl -u 'default:1234qwer!!' "http://${NLB_DNS}/?query=SELECT%20version()"
```

## Key Points

### Gateway API + Cilium + AWS NLB 연동 시 주의사항

1. **Target Type 설정**: Cilium Gateway는 `instance` target type 사용 필요
   - `ip` target type 사용 시 EndpointSlice가 virtual IP(192.192.192.192)를 반환하여 Target Group이 비어있게 됨
   - `service.beta.kubernetes.io/aws-load-balancer-nlb-target-type: "instance"` 설정 필수

2. **annotations 위치**: Gateway spec.infrastructure.annotations에 AWS LB annotations 배치
   - Gateway metadata.annotations는 Service로 전파되지 않음

3. **필수 컴포넌트**:
   - Gateway API CRDs (v1.2.0+)
   - AWS Load Balancer Controller (Helm)
   - IAM OIDC Provider (IRSA용)

## Troubleshooting

### NLB Target이 비어있는 경우
```bash
# Target Group 상태 확인
kubectl get targetgroupbinding -A

# Target Health 확인
aws elbv2 describe-target-health --target-group-arn <TARGET_GROUP_ARN>
```

### Gateway가 Programmed 상태가 되지 않는 경우
```bash
# GatewayClass 상태 확인
kubectl get gatewayclass

# Gateway 상태 확인
kubectl describe gateway main-gateway -n default
```

## Directory Structure

```
service/
├── common/
│   ├── 00_gatewayclass.yaml  # Cilium GatewayClass
│   └── 01_gw.yaml            # Main Gateway (NLB)
└── click/
    ├── 01_svc.yaml           # ClickHouse StatefulSet (with EBS)
    ├── 01_svc_test.yaml      # ClickHouse Deployment (emptyDir)
    └── 05_route.yaml         # HTTPRoute for ClickHouse
```

## Reference

- [Cilium Gateway API](https://docs.cilium.io/en/stable/network/servicemesh/gateway-api/gateway-api/)
- [AWS Load Balancer Controller](https://docs.aws.amazon.com/eks/latest/userguide/lbc-helm.html)
- [Kubernetes Gateway API](https://gateway-api.sigs.k8s.io/)
- [Cilium EKS ENI Install](https://cilium.io/blog/2025/06/19/eks-eni-install/)
- [Karpenter](https://karpenter.sh/docs/getting-started/getting-started-with-karpenter/)