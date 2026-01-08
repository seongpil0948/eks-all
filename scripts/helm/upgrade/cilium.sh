#!/bin/bash

helm upgrade cilium cilium/cilium --version 1.19.0-pre.3 \
    --namespace kube-system \
    --set eni.enabled=true \
    --set ipam.mode=eni \
    --set egressMasqueradeInterfaces=eth+ \
    --set routingMode=native \
    --set gatewayAPI.enabled=true \
    --set kubeProxyReplacement=true \
    --set k8sServiceHost=22869DAD986910C03EA0A6F69F1AD8CD.gr7.ap-northeast-2.eks.amazonaws.com \
    --set k8sServicePort=443 \
    --set hubble.relay.enabled=true \
    --set hubble.ui.enabled=true
    # ClusterMesh (uncomment if multi-cluster needed)
    # --set cluster.name=theshop-eks-general \
    # --set cluster.id=1 \
    # --set clustermesh.useAPIServer=true \
    # --set clustermesh.apiserver.service.type=LoadBalancer