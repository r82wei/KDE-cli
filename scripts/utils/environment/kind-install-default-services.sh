#!/bin/bash

# fix local-path-storage configmap
kubectl patch configmap local-path-config -n local-path-storage --type merge -p '{"data": {"config.json": "{\n  \"sharedFileSystemPath\": \"/opt/local-path-provisioner\"\n}"}}'
kubectl patch configmap local-path-config -n local-path-storage --type merge -p '{"data":{"teardown":"#!/bin/sh\nset -eu\necho \"[INFO] Skipping data deletion for ${VOL_DIR}\"\ntrue"}}'
kubectl -n local-path-storage rollout restart deployment local-path-provisioner
# 用 rollout status 而不是 kubectl wait pod：rollout restart 之後新的 Pod 可能還沒建立，
# kubectl wait 會直接回報 no matching resources found 而不等待（kind v0.33.0 上實際發生）。
# rollout status 會等到新版本的 Pod 全部就緒。
kubectl -n local-path-storage rollout status deployment/local-path-provisioner --timeout=300s

# Install local-path storage class
kubectl apply -f - <<EOF
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: local-path
  annotations:
    storageclass.kubernetes.io/is-default-class: "true"
provisioner: rancher.io/local-path
parameters:
  archiveOnDelete: 'false'
  # 結尾的 / 是必要的：kind v0.33.0 內建的 provisioner（上游 v0.0.34）要求渲染結果以
  # "<namespace>/<pvc>/" 開頭，少了 / 會報 "pathPattern must start with ..." 而無法建立 PV。
  # 實際目錄經正規化後仍是 <namespace>/<pvc>；舊版 provisioner 也適用。
  pathPattern: "{{ .PVC.Namespace }}/{{ .PVC.Name }}/"
reclaimPolicy: Delete
volumeBindingMode: Immediate
EOF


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

