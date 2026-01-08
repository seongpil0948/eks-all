#!/bin/bash

# Hubble CLI port-forward (localhost:4245)
kubectl port-forward -n kube-system svc/hubble-ui 8080:80

# Hubble UI (opens browser at localhost:12000)
# cilium hubble ui