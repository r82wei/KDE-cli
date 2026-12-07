#!/bin/bash

# 在 deploy-env 容器中執行（見 start_k3d）。
# K3D_LOCAL_PATH_PROVISIONER_MANIFEST 由 start_k3d 帶入，內容為 k3d-local-path-provisioner.yaml。
# k3s 內建的 local-storage 已用 --disable=local-storage 停用，這裡安裝 kde 自己的版本，
# 設定與 kind 相同（見 docs/adr/0002-k3d-own-local-path-provisioner.md）。

if [[ -z "${K3D_LOCAL_PATH_PROVISIONER_MANIFEST}" ]]; then
    echo "❌ 缺少 local-path-provisioner manifest（K3D_LOCAL_PATH_PROVISIONER_MANIFEST）" >&2
    exit 1
fi

# Install local-path-provisioner 與 local-path storage class
if ! printf '%s\n' "${K3D_LOCAL_PATH_PROVISIONER_MANIFEST}" | kubectl apply -f -; then
    echo "❌ 安裝 local-path-provisioner 失敗" >&2
    exit 1
fi
kubectl -n local-path-storage rollout status deployment/local-path-provisioner --timeout=300s

# Install ingress-nginx
helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx
helm repo update
helm install ingress-nginx ingress-nginx/ingress-nginx \
    -n ingress-nginx --create-namespace \
    --hide-notes \
    --set controller.service.type=NodePort \
    --set controller.config.enable-access-log=true \
    --set controller.allowSnippetAnnotations=true \
    --set controller.annotationsRiskLevel=Critical \
    --set controller.service.nodePorts.http=30080 \
    --set controller.service.nodePorts.https=30443
