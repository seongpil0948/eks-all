#!/bin/bash
# =============================================================================
# Argo CD Installation Script
# =============================================================================
#
# 사용법:
#   ./scripts/helm/upgrade/argocd.sh
#
# 사전 요구사항:
#   1. Namespace 생성: kubectl apply -f service/argocd/00_ns.yaml
#   2. Secrets 적용: kubectl apply -f service/argocd/01_secrets.yaml
#   3. Pod Identity Association 생성 (Image Updater용)
#
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/../../.." && pwd)"

# Configuration
ARGOCD_NAMESPACE="argocd"
ARGOCD_CHART_VERSION="9.3.4"  # https://artifacthub.io/packages/helm/argo/argo-cd
IMAGE_UPDATER_VERSION="1.0.4"  # https://artifacthub.io/packages/helm/argo/argocd-image-updater

echo "========================================"
echo "Argo CD Installation"
echo "========================================"

# Add Helm repository
echo "[1/5] Adding Argo Helm repository..."
helm repo add argo https://argoproj.github.io/argo-helm
helm repo update

# Create namespace if not exists
echo "[2/5] Ensuring namespace exists..."
kubectl apply -f "${ROOT_DIR}/service/argocd/00_ns.yaml"

# Check if secrets exist
echo "[3/5] Checking secrets..."
if ! kubectl get secret argocd-gitlab-creds -n "${ARGOCD_NAMESPACE}" &>/dev/null; then
    echo "WARNING: argocd-gitlab-creds secret not found!"
    echo "Please create it: kubectl apply -f service/argocd/01_secrets.yaml"
    echo "After replacing <BASE64_USERNAME> and <BASE64_TOKEN> with actual values"
fi

# Install Argo CD
echo "[4/5] Installing Argo CD..."
helm upgrade --install argocd argo/argo-cd \
    --namespace "${ARGOCD_NAMESPACE}" \
    --version "${ARGOCD_CHART_VERSION}" \
    --values "${ROOT_DIR}/values/argocd.yaml" \
    --wait \
    --timeout 10m

# Install Image Updater
echo "[5/5] Installing Argo CD Image Updater..."
helm upgrade --install argocd-image-updater argo/argocd-image-updater \
    --namespace "${ARGOCD_NAMESPACE}" \
    --version "${IMAGE_UPDATER_VERSION}" \
    --values "${ROOT_DIR}/values/argocd-image-updater.yaml" \
    --wait \
    --timeout 5m

echo ""
echo "========================================"
echo "Installation Complete!"
echo "========================================"
echo ""
echo "Next steps:"
echo "  1. Apply HTTPRoute:"
echo "     kubectl apply -f service/argocd/05_argocd-route.yaml"
echo ""
echo "  2. Get initial admin password:"
echo "     kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d"
echo ""
echo "  3. Access Argo CD UI:"
echo "     https://argocd.dwoong.com"
echo ""
echo "  4. Create Pod Identity for Image Updater (ECR access):"
echo "     eksctl create podidentityassociation \\"
echo "       --cluster theshop-eks-general \\"
echo "       --namespace argocd \\"
echo "       --service-account-name argocd-image-updater \\"
echo "       --role-arn arn:aws:iam::725129837589:role/argocd-image-updater-ecr-role"
echo ""
echo "  5. Apply Applications:"
echo "     kubectl apply -f service/argocd/10_app-demo-k8s-dev.yaml"
echo "     kubectl apply -f service/argocd/10_app-demo-k8s-prd.yaml"
