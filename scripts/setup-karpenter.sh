#!/bin/bash
# =============================================================================
# Karpenter 설치 자동화 스크립트
# =============================================================================
# EKS 클러스터에 Karpenter를 설치하기 위한 사전 준비 작업을 자동화합니다.
#
# 주요 기능:
#   - 공식 Karpenter CloudFormation 템플릿 다운로드 및 배포
#   - IAM Role 생성 (Node Role, Controller Role)
#   - 서브넷/보안그룹 태깅 (Karpenter 리소스 검색용)
#   - aws-auth ConfigMap 업데이트
#   - Pod Identity Association 생성 (IRSA 대신 사용)
#
# 사용법:
#   chmod +x scripts/setup-karpenter.sh
#   ./scripts/setup-karpenter.sh
#
# 사전 요구사항:
#   - AWS CLI 설정 완료
#   - eksctl 설치
#   - kubectl 클러스터 접근 설정
#   - jq, curl 설치
#
# 참고: https://karpenter.sh/docs/getting-started/getting-started-with-karpenter/
# =============================================================================

set -euo pipefail

# =============================================================================
# 환경 변수 설정
# =============================================================================
# 클러스터 기본 정보
CLUSTER_NAME="theshop-eks-general"
AWS_REGION="ap-northeast-2"
AWS_ACCOUNT_ID="725129837589"
AWS_PARTITION="aws"  # 중국: aws-cn, GovCloud: aws-us-gov

# Karpenter 버전 - 공식 릴리스 페이지에서 최신 버전 확인
# https://github.com/aws/karpenter-provider-aws/releases
KARPENTER_VERSION="1.8.3"
KARPENTER_NAMESPACE="kube-system"

# CloudFormation 템플릿 임시 파일 경로
TEMPOUT="$(mktemp)"

# =============================================================================
# 로깅 함수
# =============================================================================
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

log_info()  { echo -e "${GREEN}[INFO]${NC} $1"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1"; }
log_step()  { echo -e "\n${BLUE}========================================${NC}"; echo -e "${BLUE}$1${NC}"; echo -e "${BLUE}========================================${NC}"; }

# 스크립트 디렉토리로 이동 (프로젝트 루트)
cd "$(dirname "$0")/.."
PROJECT_ROOT="$(pwd)"

echo ""
echo "╔══════════════════════════════════════════════════════════════════╗"
echo "║           Karpenter Setup for ${CLUSTER_NAME}            ║"
echo "║                    Version: ${KARPENTER_VERSION}                            ║"
echo "╚══════════════════════════════════════════════════════════════════╝"
echo ""

# =============================================================================
# Step 1: 공식 CloudFormation 템플릿 다운로드 및 배포
# =============================================================================
# Karpenter 공식 CloudFormation 템플릿은 다음 리소스를 생성합니다:
#   - KarpenterNodeRole: Karpenter가 프로비저닝하는 노드용 IAM Role
#   - KarpenterControllerPolicy: Controller가 AWS API 호출에 사용하는 정책
#   - SQS 큐: Spot 인터럽션, 상태 변경 이벤트 수신
#   - EventBridge 규칙: EC2 이벤트를 SQS로 전달
#
# 참고: https://karpenter.sh/docs/reference/cloudformation/
# =============================================================================
log_step "Step 1: 공식 CloudFormation 템플릿 다운로드 및 배포"

log_info "Karpenter v${KARPENTER_VERSION} CloudFormation 템플릿 다운로드 중..."
curl -fsSL "https://raw.githubusercontent.com/aws/karpenter-provider-aws/v${KARPENTER_VERSION}/website/content/en/preview/getting-started/getting-started-with-karpenter/cloudformation.yaml" > "${TEMPOUT}"

log_info "템플릿 저장 위치: ${TEMPOUT}"
log_info "CloudFormation 스택 배포 중... (약 2-3분 소요)"

# CloudFormation 배포
# - CAPABILITY_NAMED_IAM: IAM 리소스 생성 권한 필요
# - ClusterName 파라미터: 리소스 이름에 클러스터명 포함
aws cloudformation deploy \
  --stack-name "Karpenter-${CLUSTER_NAME}" \
  --template-file "${TEMPOUT}" \
  --capabilities CAPABILITY_NAMED_IAM \
  --parameter-overrides "ClusterName=${CLUSTER_NAME}" \
  --no-fail-on-empty-changeset \
  --region "${AWS_REGION}"

log_info "CloudFormation 스택 배포 완료: Karpenter-${CLUSTER_NAME}"

# 생성된 리소스 ARN 조회
KARPENTER_NODE_ROLE_ARN="arn:${AWS_PARTITION}:iam::${AWS_ACCOUNT_ID}:role/KarpenterNodeRole-${CLUSTER_NAME}"
KARPENTER_CONTROLLER_POLICY_ARN="arn:${AWS_PARTITION}:iam::${AWS_ACCOUNT_ID}:policy/KarpenterControllerPolicy-${CLUSTER_NAME}"

log_info "Node Role ARN: ${KARPENTER_NODE_ROLE_ARN}"
log_info "Controller Policy ARN: ${KARPENTER_CONTROLLER_POLICY_ARN}"

# =============================================================================
# Step 2: Spot Service-Linked Role 생성
# =============================================================================
# EC2 Spot 인스턴스를 사용하려면 Service-Linked Role이 필요합니다.
# 이미 존재하는 경우 에러가 발생하지만 무시해도 됩니다.
#
# 참고: https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/spot-requests.html#service-linked-roles-spot-instance-requests
# =============================================================================
log_step "Step 2: Spot Service-Linked Role 생성"

aws iam create-service-linked-role --aws-service-name spot.amazonaws.com 2>/dev/null && \
  log_info "Spot Service-Linked Role 생성 완료" || \
  log_warn "Spot Service-Linked Role이 이미 존재합니다 (정상)"

# =============================================================================
# Step 3: Karpenter Controller Role 생성 (Pod Identity용)
# =============================================================================
# CloudFormation은 KarpenterControllerPolicy(관리형 정책)만 생성합니다.
# Pod Identity를 사용하려면 별도의 IAM Role을 생성하고 정책을 연결해야 합니다.
#
# Pod Identity vs IRSA:
#   - Pod Identity: pods.eks.amazonaws.com 서비스가 역할 위임 (권장)
#   - IRSA: OIDC Provider 기반 역할 위임 (레거시)
#
# Trust Policy는 iam/pod-identity-trust.json 파일 사용
# =============================================================================
log_step "Step 3: Karpenter Controller IAM Role 생성 (Pod Identity용)"

CONTROLLER_ROLE_NAME="${CLUSTER_NAME}-karpenter"

if aws iam get-role --role-name "${CONTROLLER_ROLE_NAME}" &>/dev/null; then
  log_warn "Controller Role '${CONTROLLER_ROLE_NAME}'이 이미 존재합니다"
  log_info "기존 Role에 정책 연결 상태 확인 중..."
else
  log_info "Controller Role 생성 중: ${CONTROLLER_ROLE_NAME}"
  
  # Pod Identity Trust Policy 사용
  # pods.eks.amazonaws.com 서비스가 sts:AssumeRole, sts:TagSession 수행 가능
  aws iam create-role \
    --role-name "${CONTROLLER_ROLE_NAME}" \
    --assume-role-policy-document file://iam/pod-identity-trust.json \
    --description "Karpenter Controller Role for ${CLUSTER_NAME} (Pod Identity)"
  
  log_info "Controller Role 생성 완료"
fi

# CloudFormation이 생성한 KarpenterControllerPolicy 연결
# 이미 연결된 경우에도 에러 없이 진행
log_info "KarpenterControllerPolicy 연결 중..."
aws iam attach-role-policy \
  --role-name "${CONTROLLER_ROLE_NAME}" \
  --policy-arn "${KARPENTER_CONTROLLER_POLICY_ARN}" 2>/dev/null || true

CONTROLLER_ROLE_ARN="arn:${AWS_PARTITION}:iam::${AWS_ACCOUNT_ID}:role/${CONTROLLER_ROLE_NAME}"
log_info "Controller Role ARN: ${CONTROLLER_ROLE_ARN}"

# =============================================================================
# Step 4: 서브넷 태깅
# =============================================================================
# Karpenter는 karpenter.sh/discovery 태그로 사용할 서브넷을 찾습니다.
# 기존 노드그룹이 사용하는 서브넷에 태그를 추가합니다.
#
# 태그 형식: karpenter.sh/discovery = <cluster-name>
# =============================================================================
log_step "Step 4: 서브넷 태깅 (karpenter.sh/discovery)"

NODEGROUPS=$(aws eks list-nodegroups \
  --cluster-name "${CLUSTER_NAME}" \
  --query 'nodegroups' \
  --output text \
  --region "${AWS_REGION}" 2>/dev/null || echo "")

if [ -z "${NODEGROUPS}" ]; then
  log_warn "노드그룹을 찾을 수 없습니다. 서브넷을 수동으로 태깅해주세요."
else
  for NODEGROUP in ${NODEGROUPS}; do
    log_info "노드그룹 처리 중: ${NODEGROUP}"
    
    SUBNETS=$(aws eks describe-nodegroup \
      --cluster-name "${CLUSTER_NAME}" \
      --nodegroup-name "${NODEGROUP}" \
      --query 'nodegroup.subnets' \
      --output text \
      --region "${AWS_REGION}")
    
    for SUBNET in ${SUBNETS}; do
      aws ec2 create-tags \
        --resources "${SUBNET}" \
        --tags "Key=karpenter.sh/discovery,Value=${CLUSTER_NAME}" \
        --region "${AWS_REGION}"
      log_info "  서브넷 태깅 완료: ${SUBNET}"
    done
  done
fi

# =============================================================================
# Step 5: 보안 그룹 태깅
# =============================================================================
# 클러스터 보안 그룹에도 동일한 태그를 추가합니다.
# Karpenter가 새 노드에 적용할 보안 그룹을 찾을 때 사용됩니다.
# =============================================================================
log_step "Step 5: 클러스터 보안 그룹 태깅"

CLUSTER_SG=$(aws eks describe-cluster \
  --name "${CLUSTER_NAME}" \
  --query "cluster.resourcesVpcConfig.clusterSecurityGroupId" \
  --output text \
  --region "${AWS_REGION}")

aws ec2 create-tags \
  --resources "${CLUSTER_SG}" \
  --tags "Key=karpenter.sh/discovery,Value=${CLUSTER_NAME}" \
  --region "${AWS_REGION}"

log_info "클러스터 보안 그룹 태깅 완료: ${CLUSTER_SG}"

# =============================================================================
# Step 6: aws-auth ConfigMap 업데이트
# =============================================================================
# Karpenter가 프로비저닝한 노드가 클러스터에 조인하려면
# KarpenterNodeRole이 aws-auth ConfigMap에 등록되어 있어야 합니다.
#
# 등록 정보:
#   - ARN: KarpenterNodeRole-<cluster-name>
#   - username: system:node:{{EC2PrivateDNSName}}
#   - groups: system:bootstrappers, system:nodes
# =============================================================================
log_step "Step 6: aws-auth ConfigMap 업데이트"

# 이미 등록되어 있는지 확인
if kubectl get configmap aws-auth -n kube-system -o yaml 2>/dev/null | grep -q "KarpenterNodeRole-${CLUSTER_NAME}"; then
  log_warn "KarpenterNodeRole이 이미 aws-auth에 등록되어 있습니다"
else
  log_info "KarpenterNodeRole을 aws-auth에 등록 중..."
  
  eksctl create iamidentitymapping \
    --cluster "${CLUSTER_NAME}" \
    --region "${AWS_REGION}" \
    --arn "${KARPENTER_NODE_ROLE_ARN}" \
    --username "system:node:{{EC2PrivateDNSName}}" \
    --group "system:bootstrappers" \
    --group "system:nodes"
  
  log_info "aws-auth ConfigMap 업데이트 완료"
fi

# =============================================================================
# Step 7: Pod Identity Association 생성
# =============================================================================
# Karpenter Pod가 AWS API를 호출할 때 사용할 IAM Role을 연결합니다.
# Pod Identity를 사용하면 ServiceAccount에 annotation 없이도 IAM 권한을 부여할 수 있습니다.
#
# 연결 정보:
#   - Namespace: kube-system
#   - ServiceAccount: karpenter
#   - Role: <cluster-name>-karpenter
# =============================================================================
log_step "Step 7: Pod Identity Association 생성"

# 기존 association 확인
EXISTING_ASSOC=$(eksctl get podidentityassociation \
  --cluster "${CLUSTER_NAME}" \
  --region "${AWS_REGION}" \
  --output json 2>/dev/null | \
  jq -r '.[] | select(.serviceAccountName=="karpenter" and .namespace=="kube-system") | .roleARN' || echo "")

if [ -n "${EXISTING_ASSOC}" ]; then
  log_warn "Karpenter Pod Identity Association이 이미 존재합니다"
  log_info "  Role ARN: ${EXISTING_ASSOC}"
else
  log_info "Pod Identity Association 생성 중..."
  
  eksctl create podidentityassociation \
    --cluster "${CLUSTER_NAME}" \
    --namespace "${KARPENTER_NAMESPACE}" \
    --service-account-name karpenter \
    --role-arn "${CONTROLLER_ROLE_ARN}" \
    --region "${AWS_REGION}"
  
  log_info "Pod Identity Association 생성 완료"
fi

# =============================================================================
# 클린업 및 완료 메시지
# =============================================================================
rm -f "${TEMPOUT}"

echo ""
echo "╔══════════════════════════════════════════════════════════════════╗"
echo "║                      설치 준비 완료!                            ║"
echo "╚══════════════════════════════════════════════════════════════════╝"
echo ""
log_info "다음 단계를 진행하세요:"
echo ""
echo "1. Karpenter Helm 설치:"
echo "   ────────────────────────────────────────────────────────────────"
echo "   helm registry logout public.ecr.aws"
echo ""
echo "   helm upgrade --install karpenter oci://public.ecr.aws/karpenter/karpenter \\"
echo "     --version \"${KARPENTER_VERSION}\" \\"
echo "     --namespace ${KARPENTER_NAMESPACE} \\"
echo "     --set \"settings.clusterName=${CLUSTER_NAME}\" \\"
echo "     --set \"settings.interruptionQueue=${CLUSTER_NAME}\" \\"
echo "     --set controller.resources.requests.cpu=1 \\"
echo "     --set controller.resources.requests.memory=1Gi \\"
echo "     --set controller.resources.limits.cpu=1 \\"
echo "     --set controller.resources.limits.memory=1Gi \\"
echo "     --wait"
echo ""
echo "   또는 values 파일 사용:"
echo "   helm upgrade --install karpenter oci://public.ecr.aws/karpenter/karpenter \\"
echo "     --version \"${KARPENTER_VERSION}\" \\"
echo "     --namespace ${KARPENTER_NAMESPACE} \\"
echo "     --values values/karpenter.yaml \\"
echo "     --wait"
echo ""
echo "2. Karpenter Pod 확인:"
echo "   ────────────────────────────────────────────────────────────────"
echo "   kubectl get pods -n ${KARPENTER_NAMESPACE} -l app.kubernetes.io/name=karpenter"
echo ""
echo "3. NodePool 및 EC2NodeClass 적용:"
echo "   ────────────────────────────────────────────────────────────────"
echo "   kubectl apply -f config/karpenter-nodepool.yaml"
echo ""
echo "4. 리소스 확인:"
echo "   ────────────────────────────────────────────────────────────────"
echo "   kubectl get nodepools"
echo "   kubectl get ec2nodeclasses"
echo ""
echo "5. 테스트 (선택사항):"
echo "   ────────────────────────────────────────────────────────────────"
echo "   # 테스트 워크로드 배포"
echo "   kubectl create deployment inflate --image=public.ecr.aws/eks-distro/kubernetes/pause:3.7"
echo "   kubectl scale deployment inflate --replicas=5"
echo ""
echo "   # Karpenter 로그 확인"
echo "   kubectl logs -n ${KARPENTER_NAMESPACE} -l app.kubernetes.io/name=karpenter -f"
echo ""
