#!/bin/bash

helm upgrade --install gitlab gitlab/gitlab \
    --namespace gitlab \
    --version 9.7.1 \
    --values values/gitlab.yaml \
    --history-max 3 \
    --wait