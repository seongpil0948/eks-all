# Pod Identity 설정 가이드

EKS Pod Identity는 IRSA(IAM Roles for Service Accounts)를 대체하는 간편한 IAM 인증 방식입니다.

## 아키텍처

```
Pod → Pod Identity Agent (169.254.170.23) → EKS Auth API → AWS STS
```

## 사전 요구사항

1. **Pod Identity Agent 설치**
   ```bash
   # EKS 애드온으로 설치 (권장)
   eksctl create addon --cluster <cluster-name> --name eks-pod-identity-agent
   ```

2. **에이전트 확인**
   ```bash
   kubectl get pods -n kube-system -l app.kubernetes.io/name=eks-pod-identity-agent
   ```

## Pod Identity 설정 절차

### 1. Trust Policy 생성

Pod Identity용 신뢰 정책은 IRSA와 다릅니다:

```json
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
```

### 2. IAM Role 생성

```bash
AWS_PAGER="" aws iam create-role \
  --role-name <RoleName> \
  --assume-role-policy-document file://iam/pod-identity-trust.json \
  --description "Pod Identity role for <ServiceName>"
```

### 3. IAM Policy 연결

```bash
# 인라인 정책 추가
AWS_PAGER="" aws iam put-role-policy \
  --role-name <RoleName> \
  --policy-name <PolicyName> \
  --policy-document file://iam/<policy>.json

# 또는 관리형 정책 연결
AWS_PAGER="" aws iam attach-role-policy \
  --role-name <RoleName> \
  --policy-arn arn:aws:iam::aws:policy/<ManagedPolicyName>
```

### 4. Pod Identity Association 생성

```bash
eksctl create podidentityassociation \
  --cluster <cluster-name> \
  --namespace <namespace> \
  --service-account-name <sa-name> \
  --role-arn arn:aws:iam::<account-id>:role/<RoleName>
```

## 프로젝트 적용 예시

### ExternalDNS

```bash
# 1. Role 생성
AWS_PAGER="" aws iam create-role \
  --role-name ExternalDNSPodIdentityRole \
  --assume-role-policy-document file://iam/pod-identity-trust.json

# 2. Route53 정책 연결
AWS_PAGER="" aws iam put-role-policy \
  --role-name ExternalDNSPodIdentityRole \
  --policy-name ExternalDNSRoute53Policy \
  --policy-document file://iam/external-dns-policy.json

# 3. Pod Identity Association 생성
eksctl create podidentityassociation \
  --cluster theshop-eks-general \
  --namespace kube-system \
  --service-account-name external-dns \
  --role-arn arn:aws:iam::725129837589:role/ExternalDNSPodIdentityRole
```

### AWS Load Balancer Controller

```bash
eksctl create podidentityassociation \
  --cluster theshop-eks-general \
  --namespace kube-system \
  --service-account-name aws-load-balancer-controller \
  --role-arn arn:aws:iam::725129837589:role/AWSLoadBalancerControllerPodIdentityRole
```

## IRSA에서 Pod Identity로 마이그레이션

### 1. 현재 IRSA 확인

```bash
eksctl get iamserviceaccount --cluster <cluster-name>
```

### 2. Pod Identity Association 생성

기존 IRSA의 Role ARN을 사용하여 Pod Identity Association 생성

### 3. ServiceAccount 주석 제거

```bash
kubectl annotate sa -n <namespace> <sa-name> \
  eks.amazonaws.com/role-arn- --overwrite
```

### 4. IRSA 삭제

```bash
eksctl delete iamserviceaccount \
  --cluster <cluster-name> \
  --namespace <namespace> \
  --name <sa-name>
```

## 문제 해결

### Pod Identity Agent 연결 실패

```
dial tcp 169.254.170.23:80: i/o timeout
```

**원인**: Pod Identity Agent가 설치되지 않았거나 실행 중이 아님

**해결**:
```bash
kubectl get pods -n kube-system -l app.kubernetes.io/name=eks-pod-identity-agent
kubectl logs -n kube-system -l app.kubernetes.io/name=eks-pod-identity-agent
```

### 인증 정보 가져오기 실패

**원인**: Pod Identity Association이 설정되지 않았거나 Role ARN이 잘못됨

**확인**:
```bash
eksctl get podidentityassociation --cluster <cluster-name>
```

## 참고 자료

- [EKS Pod Identity 공식 문서](https://docs.aws.amazon.com/eks/latest/userguide/pod-identities.html)
- [eksctl Pod Identity Association](https://eksctl.io/usage/pod-identity-associations/)
