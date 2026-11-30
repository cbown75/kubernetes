#!/usr/bin/env bash
# Regression test for the nfs-csi-controller-pv-scope admission policy
# (../controller-pv-policy.yaml).
#
# Starts a throwaway k3s in Docker with its own kubeconfig, loads the real
# rendered controller ServiceAccount, RBAC and policy, then impersonates
# csi-nfs-controller-sa: the PV writes csi-provisioner makes must pass, and
# every write outside them must be denied by the policy. It never uses your
# kubeconfig or any real cluster. Re-run it after every csi-provisioner major
# bump and every Kubernetes minor upgrade.
#
# Needs: docker, kubectl, kustomize, yq. Run from anywhere:
#   clusters/korriban/infrastructure/storage/nfs-csi/tests/pv-policy-test.sh [k3s-image]
set -euo pipefail

IMAGE="${1:-rancher/k3s:v1.34.3-k3s1@sha256:71abd3a56f57884c62732e0e0d87606052cb5f8555b7db7e8e33c04570b8175c}"
# It runs --privileged, so only accept a digest-pinned rancher/k3s image.
[[ $IMAGE =~ ^rancher/k3s:[^@[:space:]]+@sha256:[a-f0-9]{64}$ ]] \
  || { echo "refusing to run: image must be rancher/k3s:<tag>@sha256:<digest>"; exit 1; }
DIR=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(mktemp -d)
export KUBECONFIG="$WORK/kubeconfig"
chmod 700 "$WORK"
CNAME="nfs-vap-test-$$-$RANDOM"
cleanup() { docker rm -f -v "$CNAME" >/dev/null 2>&1; rm -rf "$WORK"; }
trap cleanup EXIT

CID=$(docker run -d --name "$CNAME" --privileged -p 127.0.0.1::6443 "$IMAGE" \
  server --disable=traefik,servicelb,metrics-server --tls-san 127.0.0.1)
PORT=$(docker port "$CID" 6443/tcp | head -1 | sed 's/.*://')
[ -n "$PORT" ] || { echo "SETUP FAILED: no host port for the k3s API"; exit 1; }
ready=0
for _ in $(seq 1 90); do
  docker exec "$CID" kubectl get nodes 2>/dev/null | grep -q ' Ready ' && { ready=1; break; }; sleep 2
done
[ "$ready" = 1 ] || { echo "SETUP FAILED: k3s node never became Ready"; exit 1; }
docker exec "$CID" cat /etc/rancher/k3s/k3s.yaml \
  | sed "s#https://127.0.0.1:6443#https://127.0.0.1:$PORT#" > "$KUBECONFIG"
[ "$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')" = "https://127.0.0.1:$PORT" ] \
  || { echo "refusing to run: kubeconfig is not the throwaway cluster"; exit 1; }

kustomize build "$DIR" > "$WORK/rendered.yaml"
yq 'select(.kind == "ServiceAccount" or .kind == "ClusterRole" or .kind == "ClusterRoleBinding"
  or .kind == "ValidatingAdmissionPolicy" or .kind == "ValidatingAdmissionPolicyBinding")' \
  "$WORK/rendered.yaml" > "$WORK/policy.yaml"
for k in ServiceAccount ClusterRole ClusterRoleBinding ValidatingAdmissionPolicy ValidatingAdmissionPolicyBinding; do
  [ -n "$(yq "select(.kind == \"$k\") | .kind" "$WORK/policy.yaml")" ] \
    || { echo "SETUP FAILED: rendered output has no $k"; exit 1; }
done
kubectl apply -f "$WORK/policy.yaml" >/dev/null

warnings=$(kubectl get validatingadmissionpolicy nfs-csi-controller-pv-scope \
  -o jsonpath='{.status.typeChecking.expressionWarnings}' 2>/dev/null || true)
SA=system:serviceaccount:kube-system:csi-nfs-controller-sa
FZ=external-provisioner.volume.kubernetes.io/finalizer
POLICY=nfs-csi-controller-pv-scope
FAIL=0
as_sa() { kubectl --as="$SA" "$@"; }

# pv <name> [key=value ...]: an NFS PV shaped like csi-provisioner creates.
# Overrides: server, share, subdir, handle, sc, driver, policy, finalizers.
pv() {
  local name=$1; shift
  local server=holocron.home.cwbtech.net share=/volume1/kubernetes subdir=$name
  local handle="" sc=nfs-holocron-general driver=nfs.csi.k8s.io policy=Delete finalizers="[$FZ]"
  local kv; for kv in "$@"; do local "${kv%%=*}=${kv#*=}"; done
  [ -n "$handle" ] || handle="$server#${share#/}#$subdir##"
  cat <<EOF
apiVersion: v1
kind: PersistentVolume
metadata:
  name: $name
  annotations:
    pv.kubernetes.io/provisioned-by: $driver
  finalizers: $finalizers
spec:
  accessModes: [ReadWriteOnce]
  capacity: {storage: 1Gi}
  persistentVolumeReclaimPolicy: $policy
  storageClassName: $sc
  claimRef: {namespace: default, name: claim-$name}
  csi:
    driver: $driver
    volumeHandle: "$handle"
    volumeAttributes:
      server: $server
      share: $share
      subdir: $subdir
EOF
}

# expect_allow <label> <cmd...> / expect_deny <label> <cmd...>
expect_allow() {
  local label=$1; shift
  if out=$("$@" 2>&1); then echo "ok    allow: $label"
  else echo "FAIL  allow: $label -> $out"; FAIL=1; fi
}
expect_deny() {
  local label=$1; shift
  if out=$("$@" 2>&1); then echo "FAIL  deny:  $label (was allowed)"; FAIL=1
  elif grep -q "$POLICY" <<<"$out"; then echo "ok    deny:  $label"
  else echo "FAIL  deny:  $label (denied, but not by $POLICY) -> $out"; FAIL=1; fi
}

# The policy takes a moment to load; wait until it denies a hostPath PV.
loaded=0
for _ in $(seq 1 30); do
  out=$(cat <<EOF | as_sa create -f - 2>&1 || true
apiVersion: v1
kind: PersistentVolume
metadata: {name: probe}
spec:
  accessModes: [ReadWriteOnce]
  capacity: {storage: 1Gi}
  hostPath: {path: /}
EOF
)
  grep -q "$POLICY" <<<"$out" && { loaded=1; break; }
  kubectl delete pv probe --wait=false >/dev/null 2>&1 || true
  sleep 2
done
[ "$loaded" = 1 ] || { echo "SETUP FAILED: policy never took effect: $out"; exit 1; }
if [ -n "$warnings" ]; then echo "FAIL  type checking: $warnings"; FAIL=1; fi

# Fixtures created by the admin: another driver's PV and a static in-tree NFS PV.
pv syn driver=csi.san.synology.com sc=synology-holocron-general policy=Retain finalizers='[]' \
  | kubectl create -f - >/dev/null
cat <<EOF | kubectl create -f - >/dev/null
apiVersion: v1
kind: PersistentVolume
metadata: {name: static-media}
spec:
  accessModes: [ReadWriteMany]
  capacity: {storage: 1Gi}
  persistentVolumeReclaimPolicy: Retain
  nfs: {server: holocron.home.cwbtech.net, path: /volume1/media}
EOF

mp() { as_sa patch pv "$1" --type=merge -p "$2"; }
# set_fz <pv> add|drop: rewrite the finalizer list as csi-provisioner does,
# keeping whatever else is there (the pv-protection controller may remove
# kubernetes.io/pv-protection from a terminating PV at any moment).
set_fz() {
  local cur; cur=$(kubectl get pv "$1" -o json | yq -p json -o json -I0 \
    "[.metadata.finalizers // [] | .[] | select(. != \"$FZ\")]")
  [ "$2" = add ] && cur=$(yq -p json -o json -I0 ". + [\"$FZ\"]" <<<"$cur")
  mp "$1" "{\"metadata\":{\"finalizers\":$cur}}"
}
c() { pv "$@" | as_sa create -f -; }
raw() { as_sa create -f - <<<"$1"; }

echo "-- what csi-provisioner does"
for s in /volume1/arr /volume1/k8s-postgres /volume1/kubernetes /volume1/kubernetes-backup /volume1/kubernetes-config /volume1/kubernetes-fast; do
  expect_allow "create on $s" c "pvc-ok${s//\//-}" "share=$s"
done
P=pvc-ok-volume1-kubernetes
expect_allow "remove own finalizer" set_fz $P drop
expect_allow "add own finalizer" set_fz $P add
expect_allow "delete NFS PV" as_sa delete pv $P --wait=false
expect_allow "remove own finalizer while terminating" set_fz $P drop

echo "-- creates outside the provisioner's shape"
Q=pvc-ok-volume1-kubernetes-fast
expect_deny "hostPath PV" raw '{"apiVersion":"v1","kind":"PersistentVolume","metadata":{"name":"evil-hostpath"},"spec":{"accessModes":["ReadWriteOnce"],"capacity":{"storage":"1Gi"},"hostPath":{"path":"/etc"}}}'
expect_deny "in-tree NFS PV" raw '{"apiVersion":"v1","kind":"PersistentVolume","metadata":{"name":"evil-intree"},"spec":{"accessModes":["ReadWriteOnce"],"capacity":{"storage":"1Gi"},"nfs":{"server":"holocron.home.cwbtech.net","path":"/volume1/media"}}}'
expect_deny "subdir not the PV name" c pvc-evil1 subdir=pvc-other
expect_deny "another server" c pvc-evil2 server=10.0.0.9
expect_deny "share outside the storage classes" c pvc-evil3 share=/volume1/media
expect_deny "share root (empty subdir)" c pvc-evil4 subdir=
expect_deny "handle points elsewhere" c pvc-evil5 "handle=holocron.home.cwbtech.net#volume1/k8s-postgres#pvc-evil5##"
expect_deny "handle with onDelete field" c pvc-evil6 "handle=holocron.home.cwbtech.net#volume1/kubernetes#pvc-evil6##delete"
expect_deny "storage class outside nfs-holocron-*" c pvc-evil7 sc=synology-holocron-general
expect_deny "another driver" c pvc-evil8 driver=csi.san.synology.com

echo "-- updates beyond the provisioner finalizer"
expect_deny "change reclaimPolicy" mp $Q '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}'
expect_deny "repoint claimRef" mp $Q '{"spec":{"claimRef":{"namespace":"evil","name":"take"}}}'
expect_deny "mountOptions" mp $Q '{"spec":{"mountOptions":["nolock"]}}'
expect_deny "add label" mp $Q '{"metadata":{"labels":{"x":"y"}}}'
expect_deny "change annotation" mp $Q '{"metadata":{"annotations":{"pv.kubernetes.io/provisioned-by":"x"}}}'
expect_deny "strip pv-protection" mp $Q "{\"metadata\":{\"finalizers\":[\"$FZ\"]}}"
expect_deny "add another finalizer" mp $Q "{\"metadata\":{\"finalizers\":[\"kubernetes.io/pv-protection\",\"$FZ\",\"x/y\"]}}"
expect_deny "finalizer on another driver's PV" mp syn "{\"metadata\":{\"finalizers\":[\"$FZ\"]}}"
expect_deny "reclaimPolicy on another driver's PV" mp syn '{"spec":{"persistentVolumeReclaimPolicy":"Delete"}}'
expect_deny "reclaimPolicy on a static NFS PV" mp static-media '{"spec":{"persistentVolumeReclaimPolicy":"Delete"}}'

echo "-- deletes"
expect_deny "delete another driver's PV" as_sa delete pv syn --wait=false
expect_deny "delete a static NFS PV" as_sa delete pv static-media --wait=false

echo "-- scope: other users are not affected"
expect_allow "admin changes reclaimPolicy" kubectl patch pv syn --type=merge -p '{"spec":{"persistentVolumeReclaimPolicy":"Delete"}}'

[ "$FAIL" = 0 ] && echo "PASS" || { echo "FAILED"; exit 1; }
