# Java Observability on EKS

이 문서는 EKS 클러스터에서 Java 애플리케이션의 Logging, Metrics, Tracing 설정을 안내합니다.

## Architecture

```
┌─────────────────────────────────────────────────────────────────────────────────┐
│                         theshop-eks-general Cluster                             │
│                                                                                 │
│  ┌──────────────────┐  ┌──────────────────┐  ┌──────────────────┐              │
│  │ Java App Pod     │  │ Java App Pod     │  │ GitLab Pods      │              │
│  │ (Spring Boot)    │  │ (Quarkus/etc)    │  │ (webservice,     │              │
│  │                  │  │                  │  │  sidekiq, etc)   │              │
│  └────────┬─────────┘  └────────┬─────────┘  └────────┬─────────┘              │
│           │ stdout              │ stdout              │ stdout                 │
│           │ /metrics            │ /metrics            │                        │
│           ▼                     ▼                     ▼                        │
│  ┌─────────────────────────────────────────────────────────────────┐           │
│  │              CloudWatch Agent (amazon-cloudwatch ns)            │           │
│  │              └─ Fluent Bit (Log collection)                     │           │
│  └─────────────────────────────────────────────────────────────────┘           │
│           │                                                                    │
│           │                     ┌─────────────────────────────────┐            │
│           │                     │ GitLab Prometheus               │            │
│           │                     │ (gitlab ns)                     │────────┐   │
│           │                     │ └─ Remote Write to AMP          │        │   │
│           │                     └─────────────────────────────────┘        │   │
│           ▼                                                                ▼   │
└───────────┼────────────────────────────────────────────────────────────────┼───┘
            │                                                                │
            ▼                                                                ▼
    ┌───────────────┐                                          ┌─────────────────┐
    │ CloudWatch    │                                          │ Amazon Managed  │
    │ Logs          │                                          │ Prometheus (AMP)│
    │               │                                          │ ws-5a7e8999-... │
    └───────────────┘                                          └─────────────────┘
            │                                                          │
            └──────────────────────┬───────────────────────────────────┘
                                   ▼
                          ┌─────────────────┐
                          │ Amazon Managed  │
                          │ Grafana (AMG)   │
                          │ (Optional)      │
                          └─────────────────┘
```

## 현재 설치된 구성 요소

| Component | Namespace | Purpose |
|-----------|-----------|---------|
| CloudWatch Agent | amazon-cloudwatch | 메트릭 수집 |
| Fluent Bit | amazon-cloudwatch | 로그 수집 → CloudWatch Logs |
| GitLab Prometheus | gitlab | GitLab 메트릭 → AMP Remote Write |

---

## 1. Logging

### 1.1 CloudWatch Logs 구조

```
/aws/containerinsights/theshop-eks-general/
├── application           # 애플리케이션 로그 (stdout/stderr)
├── dataplane             # kubelet, kube-proxy 등
├── host                  # 노드 시스템 로그
├── performance           # 컨테이너/Pod 메트릭
└── prometheus            # Prometheus scrape 로그
```

### 1.2 Spring Boot 로그 설정 (권장)

JSON 포맷으로 출력하면 CloudWatch Logs Insights에서 쿼리하기 좋습니다.

```xml
<!-- logback-spring.xml -->
<?xml version="1.0" encoding="UTF-8"?>
<configuration>
    <springProfile name="kubernetes">
        <appender name="CONSOLE" class="ch.qos.logback.core.ConsoleAppender">
            <encoder class="net.logstash.logback.encoder.LogstashEncoder">
                <includeMdcKeyName>traceId</includeMdcKeyName>
                <includeMdcKeyName>spanId</includeMdcKeyName>
            </encoder>
        </appender>
        <root level="INFO">
            <appender-ref ref="CONSOLE"/>
        </root>
    </springProfile>

    <springProfile name="!kubernetes">
        <appender name="CONSOLE" class="ch.qos.logback.core.ConsoleAppender">
            <encoder>
                <pattern>%d{HH:mm:ss.SSS} [%thread] %-5level %logger{36} - %msg%n</pattern>
            </encoder>
        </appender>
        <root level="DEBUG">
            <appender-ref ref="CONSOLE"/>
        </root>
    </springProfile>
</configuration>
```

**의존성 추가** (JSON 로그용):
```kotlin
// build.gradle.kts
implementation("net.logstash.logback:logstash-logback-encoder:7.4")
```

### 1.3 CloudWatch Logs Insights 쿼리 예시

```sql
-- 에러 로그 검색
fields @timestamp, @message, kubernetes.pod_name
| filter @logStream like /demo-k8s/
| filter level = "ERROR"
| sort @timestamp desc
| limit 100

-- 특정 traceId로 요청 추적
fields @timestamp, @message
| filter traceId = "abc123def456"
| sort @timestamp asc

-- 느린 요청 (응답시간 > 1초)
fields @timestamp, @message, responseTime
| filter responseTime > 1000
| sort responseTime desc
| limit 50
```

### 1.4 로그 보존 기간 설정

```bash
# 로그 보존 기간 설정 (30일)
aws logs put-retention-policy \
    --log-group-name /aws/containerinsights/theshop-eks-general/application \
    --retention-in-days 30
```

---

## 2. Metrics

### 2.1 Spring Boot Actuator 설정

```yaml
# application.yml
management:
  endpoints:
    web:
      exposure:
        include: health,info,metrics,prometheus
      base-path: /actuator
  endpoint:
    health:
      show-details: when_authorized
      probes:
        enabled: true
  metrics:
    tags:
      application: ${spring.application.name}
      namespace: ${KUBERNETES_NAMESPACE:default}
```

### 2.2 Prometheus 메트릭 노출

```kotlin
// build.gradle.kts
implementation("org.springframework.boot:spring-boot-starter-actuator")
runtimeOnly("io.micrometer:micrometer-registry-prometheus")
```

```yaml
# application.yml
management:
  prometheus:
    metrics:
      export:
        enabled: true
```

### 2.3 Kubernetes Pod Annotations

Prometheus가 메트릭을 스크래핑하도록 설정:

```yaml
# deployment.yaml
spec:
  template:
    metadata:
      annotations:
        prometheus.io/scrape: "true"
        prometheus.io/port: "8080"
        prometheus.io/path: "/actuator/prometheus"
```

### 2.4 OTLP 메트릭 (ADOT 사용 시)

AWS Distro for OpenTelemetry (ADOT) Collector 사용 시:

```kotlin
// build.gradle.kts
runtimeOnly("io.micrometer:micrometer-registry-otlp")
```

```yaml
# application.yml
management:
  otlp:
    metrics:
      export:
        enabled: true
        url: http://adot-collector.amazon-cloudwatch:4318/v1/metrics
        step: 60s
```

### 2.5 주요 Java 메트릭

| Metric | 설명 | 알람 임계값 |
|--------|-----|-----------|
| `jvm_memory_used_bytes{area="heap"}` | JVM 힙 사용량 | < 80% of max |
| `jvm_gc_pause_seconds` | GC 일시정지 시간 | p99 < 200ms |
| `jvm_threads_live_threads` | 활성 스레드 수 | < 500 |
| `http_server_requests_seconds` | HTTP 요청 지연시간 | p99 < 1s |
| `hikaricp_connections_active` | DB 커넥션 사용 | < 80% of max |
| `tomcat_threads_busy_threads` | Tomcat 활성 스레드 | < 80% of max |

### 2.6 AMP (Amazon Managed Prometheus)

현재 GitLab Prometheus가 AMP로 Remote Write 설정됨:

```yaml
# values/gitlab.yaml
prometheus:
  server:
    remoteWrite:
      - url: "https://aps-workspaces.ap-northeast-2.amazonaws.com/workspaces/ws-5a7e8999-8f8e-4339-86ff-64c80c837502/api/v1/remote_write"
        sigv4:
          region: ap-northeast-2
```

다른 애플리케이션도 같은 AMP 워크스페이스에 메트릭 전송 가능:

```yaml
# Prometheus ConfigMap
remoteWrite:
  - url: "https://aps-workspaces.ap-northeast-2.amazonaws.com/workspaces/ws-5a7e8999-8f8e-4339-86ff-64c80c837502/api/v1/remote_write"
    sigv4:
      region: ap-northeast-2
```

---

## 3. Tracing

### 3.1 OpenTelemetry 자동 계측

Java Agent를 사용한 자동 계측 (코드 변경 없음):

```dockerfile
# Dockerfile
FROM eclipse-temurin:21-jre-alpine

# OpenTelemetry Java Agent 다운로드
ADD https://github.com/open-telemetry/opentelemetry-java-instrumentation/releases/download/v2.1.0/opentelemetry-javaagent.jar /app/otel-agent.jar

COPY app.jar /app/app.jar

ENTRYPOINT ["java", \
    "-javaagent:/app/otel-agent.jar", \
    "-jar", "/app/app.jar"]
```

```yaml
# deployment.yaml
spec:
  template:
    spec:
      containers:
        - name: app
          env:
            - name: OTEL_SERVICE_NAME
              value: "my-java-app"
            - name: OTEL_EXPORTER_OTLP_ENDPOINT
              value: "http://adot-collector.amazon-cloudwatch:4317"
            - name: OTEL_TRACES_EXPORTER
              value: "otlp"
            - name: OTEL_METRICS_EXPORTER
              value: "otlp"
            - name: OTEL_LOGS_EXPORTER
              value: "none"  # 로그는 Fluent Bit으로 수집
            - name: OTEL_RESOURCE_ATTRIBUTES
              value: "service.namespace=$(NAMESPACE),k8s.pod.name=$(POD_NAME)"
            - name: NAMESPACE
              valueFrom:
                fieldRef:
                  fieldPath: metadata.namespace
            - name: POD_NAME
              valueFrom:
                fieldRef:
                  fieldPath: metadata.name
```

### 3.2 Spring Boot + Micrometer Tracing

코드 기반 계측 (더 세밀한 제어):

```kotlin
// build.gradle.kts
implementation("io.micrometer:micrometer-tracing-bridge-otel")
implementation("io.opentelemetry:opentelemetry-exporter-otlp")
```

```yaml
# application.yml
management:
  tracing:
    enabled: true
    sampling:
      probability: 0.1  # 운영: 10%, 개발: 1.0 (100%)
    propagation:
      type: W3C

spring:
  application:
    name: my-java-app
```

### 3.3 X-Ray 통합

ADOT Collector가 X-Ray로 트레이스 전송:

```yaml
# ADOT Collector ConfigMap
receivers:
  otlp:
    protocols:
      grpc:
        endpoint: 0.0.0.0:4317

processors:
  batch:
    timeout: 1s

exporters:
  awsxray:
    region: ap-northeast-2
    indexed_attributes:
      - otel.resource.service.name
      - otel.resource.service.namespace

service:
  pipelines:
    traces:
      receivers: [otlp]
      processors: [batch]
      exporters: [awsxray]
```

### 3.4 X-Ray 콘솔에서 확인

```bash
# X-Ray 트레이스 검색
aws xray get-trace-summaries \
    --start-time $(date -d '1 hour ago' +%s) \
    --end-time $(date +%s) \
    --filter-expression 'service(id(name: "my-java-app"))'
```

---

## 4. ADOT Collector 배포

### 4.1 EKS Add-on으로 설치

```bash
# ADOT Add-on 설치
aws eks create-addon \
    --cluster-name theshop-eks-general \
    --addon-name adot \
    --addon-version v0.92.1-eksbuild.1 \
    --service-account-role-arn arn:aws:iam::725129837589:role/adot-collector-role

# Add-on 상태 확인
aws eks describe-addon \
    --cluster-name theshop-eks-general \
    --addon-name adot
```

### 4.2 ADOT Collector IAM Role

```json
// iam/adot-collector-policy.json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "xray:PutTraceSegments",
        "xray:PutTelemetryRecords",
        "xray:GetSamplingRules",
        "xray:GetSamplingTargets"
      ],
      "Resource": "*"
    },
    {
      "Effect": "Allow",
      "Action": [
        "aps:RemoteWrite"
      ],
      "Resource": "arn:aws:aps:ap-northeast-2:725129837589:workspace/ws-5a7e8999-8f8e-4339-86ff-64c80c837502"
    },
    {
      "Effect": "Allow",
      "Action": [
        "logs:PutLogEvents",
        "logs:CreateLogGroup",
        "logs:CreateLogStream",
        "logs:DescribeLogStreams"
      ],
      "Resource": "arn:aws:logs:ap-northeast-2:725129837589:log-group:/aws/containerinsights/*"
    }
  ]
}
```

### 4.3 ADOT Collector ConfigMap 예시

```yaml
# adot-collector-config.yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: adot-collector-config
  namespace: amazon-cloudwatch
data:
  config.yaml: |
    receivers:
      otlp:
        protocols:
          grpc:
            endpoint: 0.0.0.0:4317
          http:
            endpoint: 0.0.0.0:4318

    processors:
      batch:
        timeout: 1s
        send_batch_size: 1024
      memory_limiter:
        limit_mib: 512
        spike_limit_mib: 128
        check_interval: 5s

    exporters:
      awsxray:
        region: ap-northeast-2
      awsemf:
        region: ap-northeast-2
        namespace: JavaApps
        log_group_name: /aws/containerinsights/theshop-eks-general/prometheus
        dimension_rollup_option: NoDimensionRollup
      prometheusremotewrite:
        endpoint: https://aps-workspaces.ap-northeast-2.amazonaws.com/workspaces/ws-5a7e8999-8f8e-4339-86ff-64c80c837502/api/v1/remote_write
        auth:
          authenticator: sigv4auth
      
    extensions:
      sigv4auth:
        region: ap-northeast-2

    service:
      extensions: [sigv4auth]
      pipelines:
        traces:
          receivers: [otlp]
          processors: [memory_limiter, batch]
          exporters: [awsxray]
        metrics:
          receivers: [otlp]
          processors: [memory_limiter, batch]
          exporters: [prometheusremotewrite]
```

---

## 5. 알람 및 대시보드

### 5.1 CloudWatch Alarms

```bash
# JVM 힙 메모리 알람
aws cloudwatch put-metric-alarm \
    --alarm-name "java-app-heap-memory-high" \
    --metric-name "jvm_memory_used_bytes" \
    --namespace "JavaApps" \
    --dimensions Name=area,Value=heap Name=application,Value=my-java-app \
    --statistic Average \
    --period 300 \
    --threshold 80 \
    --comparison-operator GreaterThanThreshold \
    --evaluation-periods 3 \
    --alarm-actions arn:aws:sns:ap-northeast-2:725129837589:alerts

# HTTP 5xx 에러율 알람
aws cloudwatch put-metric-alarm \
    --alarm-name "java-app-5xx-errors" \
    --metric-name "http_server_requests_seconds_count" \
    --namespace "JavaApps" \
    --dimensions Name=status,Value=5xx Name=application,Value=my-java-app \
    --statistic Sum \
    --period 60 \
    --threshold 10 \
    --comparison-operator GreaterThanThreshold \
    --evaluation-periods 2 \
    --alarm-actions arn:aws:sns:ap-northeast-2:725129837589:alerts
```

### 5.2 Grafana Dashboard (AMG)

AMP 데이터소스를 사용한 Grafana 대시보드:

```json
{
  "panels": [
    {
      "title": "JVM Heap Usage",
      "type": "timeseries",
      "targets": [
        {
          "expr": "sum(jvm_memory_used_bytes{area=\"heap\"}) by (application) / sum(jvm_memory_max_bytes{area=\"heap\"}) by (application) * 100",
          "legendFormat": "{{application}}"
        }
      ]
    },
    {
      "title": "HTTP Request Rate",
      "type": "timeseries",
      "targets": [
        {
          "expr": "sum(rate(http_server_requests_seconds_count[5m])) by (application, uri)",
          "legendFormat": "{{application}} - {{uri}}"
        }
      ]
    },
    {
      "title": "Response Time (p99)",
      "type": "timeseries",
      "targets": [
        {
          "expr": "histogram_quantile(0.99, sum(rate(http_server_requests_seconds_bucket[5m])) by (le, application))",
          "legendFormat": "{{application}}"
        }
      ]
    }
  ]
}
```

---

## 6. 문제 해결

### 6.1 메트릭이 수집되지 않음

```bash
# Pod에서 메트릭 엔드포인트 확인
kubectl exec -it <pod-name> -- curl localhost:8080/actuator/prometheus | head -50

# Prometheus 타겟 확인 (GitLab Prometheus)
kubectl port-forward -n gitlab svc/gitlab-prometheus-server 9090:80
# 브라우저: http://localhost:9090/targets
```

### 6.2 트레이스가 X-Ray에 안 보임

```bash
# ADOT Collector 로그 확인
kubectl logs -n amazon-cloudwatch -l app=adot-collector --tail=100

# OTEL 환경변수 확인
kubectl exec -it <pod-name> -- env | grep OTEL
```

### 6.3 로그가 CloudWatch에 안 보임

```bash
# Fluent Bit 로그 확인
kubectl logs -n amazon-cloudwatch -l k8s-app=fluent-bit --tail=100

# 로그 그룹 확인
aws logs describe-log-groups --log-group-name-prefix /aws/containerinsights/theshop-eks-general
```

---

## 참고 자료

- [AWS Observability Best Practices](https://aws-observability.github.io/observability-best-practices/)
- [ADOT Documentation](https://aws-otel.github.io/docs/introduction)
- [Spring Boot Actuator](https://docs.spring.io/spring-boot/docs/current/reference/html/actuator.html)
- [Micrometer Documentation](https://micrometer.io/docs)
- [OpenTelemetry Java](https://opentelemetry.io/docs/instrumentation/java/)
- [CloudWatch Container Insights](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/ContainerInsights.html)
