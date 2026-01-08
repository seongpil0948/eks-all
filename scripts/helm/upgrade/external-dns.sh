#!/bin/bash

helm upgrade --install external-dns external-dns/external-dns \
    --namespace kube-system \
    --values values/external-dns.yaml