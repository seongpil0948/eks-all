# ExternalDNS 설정 가이드

ExternalDNS는 Kubernetes 리소스(Service, Ingress, Gateway HTTPRoute)의 hostname을 기반으로 DNS 레코드를 자동으로 관리합니다.

## 아키텍처

```
HTTPRoute (hostname: app.example.com)
         ↓
   ExternalDNS
         ↓
Route53 Hosted Zone (A/AAAA 레코드 생성)
```

## 설정 절차

### 1. IAM 정책 생성

ExternalDNS가 Route53을 관리하기 위한 권한:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": ["route53:ChangeResourceRecordSets"],
      "Resource": ["arn:aws:route53:::hostedzone/*"]
    },
    {
      "Effect": "Allow",
      "Action": [
        "route53:ListHostedZones",
        "route53:ListResourceRecordSets",
        "route53:ListTagsForResource"
      ],
      "Resource": ["*"]
    }
  ]
}
```

### 2. Pod Identity 설정

```bash
# IAM Role 생성
AWS_PAGER="" aws iam create-role \
  --role-name ExternalDNSPodIdentityRole \
  --assume-role-policy-document file://iam/pod-identity-trust.json

# Route53 정책 연결
AWS_PAGER="" aws iam put-role-policy \
  --role-name ExternalDNSPodIdentityRole \
  --policy-name ExternalDNSRoute53Policy \
  --policy-document file://iam/external-dns-policy.json

# Pod Identity Association 생성
eksctl create podidentityassociation \
  --cluster theshop-eks-general \
  --namespace kube-system \
  --service-account-name external-dns \
  --role-arn arn:aws:iam::725129837589:role/ExternalDNSPodIdentityRole
```

### 3. Helm 설치

```bash
# Helm repo 추가
helm repo add external-dns https://kubernetes-sigs.github.io/external-dns/
helm repo update

# 설치
helm upgrade --install external-dns external-dns/external-dns \
  --namespace kube-system \
  --values values/external-dns.yaml
```

### Helm Values 설명 (values/external-dns.yaml)

```yaml
# ServiceAccount 설정 (Pod Identity 사용 시 주석 불필요)
serviceAccount:
  create: true
  name: external-dns

# AWS Route53 프로바이더
provider:
  name: aws

# DNS 레코드 정책
# - sync: 리소스 삭제 시 DNS 레코드도 삭제
# - upsert-only: 생성/수정만, 삭제 안 함
policy: sync

# DNS 레코드 소스
sources:
  - service           # LoadBalancer/ExternalName Service
  - ingress           # Ingress 리소스
  - gateway-httproute # Gateway API HTTPRoute

# TXT 레코드로 소유권 추적
registry: txt
txtOwnerId: theshop-eks-general
```

## Gateway API와 연동

### HTTPRoute에 hostname 설정

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: my-app-route
  namespace: my-app
spec:
  parentRefs:
  - name: main-gateway
    namespace: default
  hostnames:
  - my-app.dwoong.com  # 이 hostname으로 DNS 레코드 생성
  rules:
  - backendRefs:
    - name: my-app-service
      port: 80
```

ExternalDNS는 Gateway의 주소(NLB DNS)를 가져와서 `my-app.dwoong.com` A/AAAA 레코드를 생성합니다.

## DNS 레코드 확인

```bash
# Route53에서 레코드 확인
AWS_PAGER="" aws route53 list-resource-record-sets \
  --hosted-zone-id <hosted-zone-id> \
  --query "ResourceRecordSets[?contains(Name, 'my-app')]"

# DNS 해석 확인
dig +short my-app.dwoong.com
```

## ExternalDNS 로그 확인

```bash
kubectl logs -n kube-system -l app.kubernetes.io/name=external-dns -f
```

정상 동작 시 로그:
```
level=info msg="Desired change: CREATE my-app.dwoong.com A"
level=info msg="4 record(s) were successfully updated"
```

## 문제 해결

### DNS 레코드가 생성되지 않음

1. **ExternalDNS 로그 확인**
   ```bash
   kubectl logs -n kube-system -l app.kubernetes.io/name=external-dns --tail=50
   ```

2. **IAM 권한 확인**
   - Route53 ListHostedZones, ChangeResourceRecordSets 권한 필요

3. **HTTPRoute hostname 확인**
   ```bash
   kubectl get httproute -A -o jsonpath='{range .items[*]}{.metadata.name}: {.spec.hostnames[*]}{"\n"}{end}'
   ```

4. **Gateway 주소 확인**
   ```bash
   kubectl get gateway -o jsonpath='{.items[*].status.addresses[*].value}'
   ```

### sync 정책에서 레코드가 삭제되지 않음

ExternalDNS는 TXT 레코드로 소유권을 추적합니다. `txtOwnerId`가 일치하는 레코드만 삭제합니다.

```bash
# TXT 레코드 확인
dig TXT cname-my-app.dwoong.com
```

## 현재 프로젝트 구성

| 항목 | 값 |
|------|-----|
| 네임스페이스 | kube-system |
| ServiceAccount | external-dns |
| Policy | sync |
| txtOwnerId | theshop-eks-general |
| Sources | service, ingress, gateway-httproute |

## 참고 자료

- [ExternalDNS 공식 문서](https://kubernetes-sigs.github.io/external-dns/)
- [ExternalDNS AWS Tutorial](https://kubernetes-sigs.github.io/external-dns/latest/tutorials/aws/)
- [Gateway API Integration](https://kubernetes-sigs.github.io/external-dns/latest/tutorials/gateway-api/)
