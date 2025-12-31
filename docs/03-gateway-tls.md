# Gateway API + TLS (ACM) 설정 가이드

Cilium Gateway API와 AWS ACM을 사용한 HTTPS 트래픽 처리 방법입니다.

## 아키텍처

```
Client (HTTPS) → NLB (TLS Termination, ACM) → Gateway (HTTP) → Service
```

**핵심 포인트**: TLS는 NLB에서 종료되고, 클러스터 내부는 HTTP로 통신합니다.

## ACM 인증서 설정

### 1. 와일드카드 인증서 요청

```bash
AWS_PAGER="" aws acm request-certificate \
  --domain-name "*.dwoong.com" \
  --subject-alternative-names "dwoong.com" \
  --validation-method DNS \
  --region ap-northeast-2 \
  --query 'CertificateArn' --output text
```

### 2. DNS 검증 레코드 조회

```bash
AWS_PAGER="" aws acm describe-certificate \
  --certificate-arn <cert-arn> \
  --query 'Certificate.DomainValidationOptions[0].ResourceRecord'
```

### 3. Route53에 검증 레코드 추가

```bash
AWS_PAGER="" aws route53 change-resource-record-sets \
  --hosted-zone-id <hosted-zone-id> \
  --change-batch '{
    "Changes": [{
      "Action": "UPSERT",
      "ResourceRecordSet": {
        "Name": "_xxx.dwoong.com.",
        "Type": "CNAME",
        "TTL": 300,
        "ResourceRecords": [{"Value": "_yyy.acm-validations.aws."}]
      }
    }]
  }'
```

### 4. 검증 대기

```bash
AWS_PAGER="" aws acm wait certificate-validated --certificate-arn <cert-arn>
```

## Gateway 설정

### Cilium Gateway에서 NLB + ACM 사용

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: main-gateway
  namespace: default
spec:
  gatewayClassName: cilium
  infrastructure:
    annotations:
      # NLB 기본 설정
      service.beta.kubernetes.io/aws-load-balancer-type: "external"
      service.beta.kubernetes.io/aws-load-balancer-nlb-target-type: "instance"
      service.beta.kubernetes.io/aws-load-balancer-scheme: "internet-facing"
      
      # ACM 인증서 연결
      service.beta.kubernetes.io/aws-load-balancer-ssl-cert: "<ACM-ARN>"
      service.beta.kubernetes.io/aws-load-balancer-ssl-ports: "443"
  
  listeners:
  # HTTP 리스너
  - name: http
    protocol: HTTP
    port: 80
    allowedRoutes:
      namespaces:
        from: All
  
  # HTTPS 리스너 (NLB에서 TLS 종료, Gateway는 HTTP로 수신)
  - name: https
    protocol: HTTP  # 주의: HTTPS가 아닌 HTTP
    port: 443
    allowedRoutes:
      namespaces:
        from: All
```

### 왜 HTTPS 리스너에 protocol: HTTP를 사용하는가?

1. **NLB TLS Termination**: ACM 인증서는 NLB 레벨에서 TLS를 종료
2. **Cilium 제한**: Cilium Gateway는 HTTPS protocol을 사용하면 Secret을 요구함
3. **단순화**: cert-manager 없이 ACM만으로 TLS 처리

```
외부 (443/HTTPS) → NLB (TLS 종료) → NodePort (HTTP) → Cilium Gateway → Pod
```

## HTTPRoute 설정

HTTPRoute는 parentRef로 Gateway의 두 리스너를 모두 참조합니다:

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
  - my-app.dwoong.com
  rules:
  - backendRefs:
    - name: my-app-service
      port: 80
```

## HTTP → HTTPS 리다이렉트 (선택사항)

간단한 방법으로는 별도의 HTTPRoute로 리다이렉트 처리:

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: http-redirect
spec:
  parentRefs:
  - name: main-gateway
    sectionName: http  # HTTP 리스너만 대상
  rules:
  - filters:
    - type: RequestRedirect
      requestRedirect:
        scheme: https
        statusCode: 301
```

## 주의사항

### 1. instance 타겟 타입 필수

Cilium Gateway는 `ip` 타겟 타입을 사용할 수 없습니다 (EndpointSlice가 가상 IP 반환).

```yaml
service.beta.kubernetes.io/aws-load-balancer-nlb-target-type: "instance"
```

### 2. allowedRoutes 설정

다른 네임스페이스의 HTTPRoute를 허용하려면:

```yaml
allowedRoutes:
  namespaces:
    from: All  # 또는 특정 네임스페이스만 허용
```

### 3. ACM 인증서 리전

ACM 인증서는 EKS 클러스터와 동일한 리전에 있어야 합니다.

## 현재 프로젝트 구성

| 항목 | 값 |
|------|-----|
| ACM 인증서 | *.dwoong.com |
| NLB 타겟 타입 | instance |
| HTTP 포트 | 80 |
| HTTPS 포트 | 443 |
| Gateway 네임스페이스 | default |

## 참고 자료

- [Cilium Gateway API 문서](https://docs.cilium.io/en/stable/network/servicemesh/gateway-api/gateway-api/)
- [AWS Load Balancer Controller Annotations](https://kubernetes-sigs.github.io/aws-load-balancer-controller/latest/guide/service/annotations/)
- [ACM 인증서 관리](https://docs.aws.amazon.com/acm/latest/userguide/acm-overview.html)
