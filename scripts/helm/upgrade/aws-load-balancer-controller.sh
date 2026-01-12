#!/bin/bash
# AWS Load Balancer Controller Helm upgrade script
# Enables TCP/UDP listener feature gate for mixed protocol NLB support

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../../.." && pwd)"
helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller \
    --namespace kube-system \
    --values "${ROOT_DIR}/values/aws-load-balancer-controller.yaml"

echo ""
echo "AWS Load Balancer Controller upgraded successfully!"
echo "Feature gate EnableTCPUDPListener is now enabled."
echo ""
echo "Next steps:"
echo "1. Verify controller restart: kubectl rollout status -n kube-system deployment/aws-load-balancer-controller"
echo "2. Add annotation to your Service: service.beta.kubernetes.io/aws-load-balancer-enable-tcp-udp-listener: \"true\""
echo "3. Re-apply the Service to create TCP_UDP listener"
