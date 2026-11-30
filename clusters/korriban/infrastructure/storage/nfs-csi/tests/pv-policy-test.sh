#!/usr/bin/env bash
# Regression test for the nfs-csi-controller-pv-scope admission policy
# (../controller-pv-policy.yaml).
#
# Starts a throwaway k3s in Docker with its own kubeconfig, loads the real
# rendered controller ServiceAccount, RBAC and policy, then impersonates
# csi-nfs-controller-sa: the PV writes csi-provisioner makes must pass, and
# every write outside them must be denied by the policy. It also builds one
# PV per NFS StorageClass, the way csi-provisioner would, from the rendered
# storage-classes.yaml plus kubernetes-private's media-storage-classes.yaml
# (PRIVATE_STORAGE_CLASSES, default ~/git/kubernetes-private/...; set it to
# "none" to skip those classes, otherwise a missing file fails), so a
# class change the policy doesn't allow fails here. It never uses your
# kubeconfig or any real cluster. Re-run it after changing an NFS
# StorageClass or the policy, and after every Kubernetes minor upgrade. It
# can't see what a new provisioner or driver release writes: after a sidecar
# bump, provision a real PVC (see the Renovate note).
#
# Needs: docker, kubectl, kustomize, yq (mikefarah v4), uuidgen. Run from anywhere:
#   clusters/korriban/infrastructure/storage/nfs-csi/tests/pv-policy-test.sh [k3s-image]
set -euo pipefail
for t in docker kubectl kustomize yq uuidgen; do
  command -v "$t" >/dev/null || { echo "SETUP FAILED: needs $t"; exit 1; }
done
yq --version 2>&1 | grep -qE 'mikefarah.* v4\.' || { echo "SETUP FAILED: needs mikefarah yq v4"; exit 1; }
PRIV=${PRIVATE_STORAGE_CLASSES:-$HOME/git/kubernetes-private/clusters/korriban/infrastructure/storage/media-storage-classes.yaml}
[ "$PRIV" = none ] || [ -f "$PRIV" ] \
  || { echo "SETUP FAILED: $PRIV not found (PRIVATE_STORAGE_CLASSES=none skips those classes)"; exit 1; }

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

SA=system:serviceaccount:kube-system:csi-nfs-controller-sa
FZ=external-provisioner.volume.kubernetes.io/finalizer
POLICY=nfs-csi-controller-pv-scope
VAP=validatingadmissionpolicy/$POLICY
FAIL=0
as_sa() { kubectl --as="$SA" "$@"; }
newid() { uuidgen | tr '[:upper:]' '[:lower:]'; }

# pv <uid> [key=value ...]: an NFS PV shaped like the ones csi-provisioner v6
# writes on korriban (same annotations, volumeAttributes keys, mountOptions),
# named pvc-<uid> and pre-bound to a claim with that uid. Overrides: name,
# server, share, subdir, handle, sc, driver, policy, extra (extra
# volumeAttributes lines), secret (a nodePublishSecretRef), mountopt, fin
# (finalizer list), claim / claimns (claimRef name / namespace), metax /
# specx (extra lines under metadata / spec).
pv() {
  local uid=$1; shift
  local name=pvc-$uid server=holocron.home.cwbtech.net share=/volume1/kubernetes subdir=""
  local handle="" sc=nfs-holocron-general driver=nfs.csi.k8s.io policy=Retain extra="" secret="" mountopt=hard
  local fin="[$FZ]" claim=claim-$uid claimns=default metax="" specx=""
  local kv
  for kv in "$@"; do
    case ${kv%%=*} in
      name|server|share|subdir|handle|sc|driver|policy|extra|secret|mountopt|fin|claim|claimns|metax|specx) local "${kv%%=*}=${kv#*=}" ;;
      *) echo "pv: unknown override '$kv'" >&2; return 2 ;;
    esac
  done
  [ -n "$subdir" ] || subdir=$name
  [ -n "$handle" ] || handle="$server#${share#/}#$subdir##"
  cat <<EOF
apiVersion: v1
kind: PersistentVolume
metadata:
  name: $name
  annotations:
    pv.kubernetes.io/provisioned-by: $driver
    volume.kubernetes.io/provisioner-deletion-secret-name: ""
    volume.kubernetes.io/provisioner-deletion-secret-namespace: ""
  finalizers: $fin
$( [ -n "$metax" ] && printf '  %s\n' "$metax")
spec:
  accessModes: [ReadWriteOnce]
  capacity: {storage: 1Gi}
  persistentVolumeReclaimPolicy: $policy
  storageClassName: $sc
  volumeMode: Filesystem
  mountOptions: [$mountopt, nfsvers=4.1, rsize=131072, wsize=131072, timeo=600, retrans=2]
  claimRef: {apiVersion: v1, kind: PersistentVolumeClaim, namespace: $claimns, name: $claim, uid: $uid}
$( [ -n "$specx" ] && printf '  %s\n' "$specx")
  csi:
    driver: $driver
    volumeHandle: "$handle"
$( [ -n "$secret" ] && printf '    nodePublishSecretRef: {name: %s, namespace: kube-system}\n' "$secret")
    volumeAttributes:
      csi.storage.k8s.io/pv/name: $name
      csi.storage.k8s.io/pvc/name: $claim
      csi.storage.k8s.io/pvc/namespace: default
      storage.kubernetes.io/csiProvisionerIdentity: 1783305852370-7358-nfs.csi.k8s.io
      server: $server
      share: $share
      subdir: "$subdir"
$( [ -n "$extra" ] && printf '      %s\n' "$extra")
EOF
}
c() { pv "$@" | as_sa create -f -; }
raw() { as_sa create -f - <<<"$1"; }
# The finalizer patches csi-provisioner sends: strategic merge, which merges
# into (or deletes from) the list instead of replacing it.
fz_drop() { as_sa patch pv "$1" --type=strategic -p "{\"metadata\":{\"\$deleteFromPrimitiveList/finalizers\":[\"$FZ\"]}}"; }
fz_add() { as_sa patch pv "$1" --type=strategic -p "{\"metadata\":{\"finalizers\":[\"$FZ\"]}}"; }
mp() { as_sa patch pv "$1" --type=merge -p "$2"; }
# wait_phase <pv> <phase>: a PV pre-bound to a claim that doesn't exist goes
# Released; one pre-bound to a real claim goes Bound.
wait_phase() {
  local _
  for _ in $(seq 1 30); do
    [ "$(kubectl get pv "$1" -o jsonpath='{.status.phase}')" = "$2" ] && return 0; sleep 1
  done
  echo "SETUP FAILED: $1 never became $2"; exit 1
}
# sc_case <StorageClass JSON>: the PV csi-provisioner creates for that class:
# its share and parameters as volumeAttributes, its mount options and
# reclaim policy, and the driver's handle format.
sc_case() {
  # Secret parameters change the annotations and secret refs csi-provisioner
  # writes, which pv() doesn't model; the policy denies them.
  if SC="$1" yq -n -e 'env(SC).parameters // {} | keys | any_c(test("^csi.storage.k8s.io/"))' >/dev/null 2>&1; then
    echo "class has csi.storage.k8s.io/* parameters, which controller-pv-policy.yaml denies"; return 1
  fi
  pv "$(newid)" | SC="$1" yq -o json '
    env(SC) as $s |
    .spec.storageClassName = $s.metadata.name |
    .spec.persistentVolumeReclaimPolicy = ($s.reclaimPolicy // "Delete") |
    .spec.mountOptions = ($s.mountOptions // []) |
    .spec.csi.volumeAttributes = ((.spec.csi.volumeAttributes | del(.server) | del(.share)) *
      $s.parameters) |
    .spec.csi.volumeHandle = $s.parameters.server + "#" + ($s.parameters.share | sub("^/"; "")) +
      "#" + .metadata.name + "##"' | as_sa create -f -
}

# expect_allow <label> <cmd...>
# expect_deny <label> <message fragment of the validation that must fire> <cmd...>
expect_allow() {
  local label=$1; shift
  if out=$("$@" 2>&1); then echo "ok    allow: $label"
  else echo "FAIL  allow: $label -> $out"; FAIL=1; fi
}
expect_deny() {
  local label=$1 want=$2; shift 2
  if out=$("$@" 2>&1); then echo "FAIL  deny:  $label (was allowed)"; FAIL=1
  elif grep -q "$POLICY" <<<"$out" && grep -qF -- "$want" <<<"$out"; then echo "ok    deny:  $label"
  else echo "FAIL  deny:  $label (expected '$want' from $POLICY) -> $out"; FAIL=1; fi
}

# The policy takes a moment to load; wait until it denies a hostPath PV.
HOSTPATH='{"apiVersion":"v1","kind":"PersistentVolume","metadata":{"name":"probe"},"spec":{"accessModes":["ReadWriteOnce"],"capacity":{"storage":"1Gi"},"hostPath":{"path":"/"}}}'
loaded=0
for _ in $(seq 1 30); do
  out=$(raw "$HOSTPATH" 2>&1 || true)
  grep -q "$POLICY" <<<"$out" && { loaded=1; break; }
  kubectl delete pv probe --wait=false >/dev/null 2>&1 || true
  sleep 2
done
[ "$loaded" = 1 ] || { echo "SETUP FAILED: policy never took effect: $out"; exit 1; }

# Type checking runs in the background: wait until the controller has
# observed this generation, then any CEL type error shows as a warning.
gen() { kubectl get $VAP -o jsonpath="{$1}"; }
for _ in $(seq 1 30); do
  [ "$(gen .status.observedGeneration)" = "$(gen .metadata.generation)" ] && break; sleep 1
done
if [ "$(gen .status.observedGeneration)" != "$(gen .metadata.generation)" ]; then
  echo "FAIL  type check never ran"; FAIL=1
elif [ -n "$(gen .status.typeChecking.expressionWarnings)" ]; then
  echo "FAIL  type check: $(gen .status.typeChecking.expressionWarnings)"; FAIL=1
else echo "ok    type check ran with no warnings"; fi

# Fixtures created by the admin: another driver's PV and a static in-tree NFS PV.
pv "$(newid)" name=syn driver=csi.san.synology.com sc=synology-holocron-general | kubectl create -f - >/dev/null
kubectl create -f - >/dev/null <<'EOF'
apiVersion: v1
kind: PersistentVolume
metadata: {name: static-nfs}
spec:
  accessModes: [ReadWriteMany]
  capacity: {storage: 1Gi}
  persistentVolumeReclaimPolicy: Retain
  nfs: {server: holocron.home.cwbtech.net, path: /volume1/static}
EOF

N="named pvc-<claimRef.uid>"; S="own subdirectory"; C="match its storage class"
O="mount options"; D="nfs.csi.k8s.io PVs"; U="only change finalizers"; F="own finalizer"
R="Released reclaimPolicy Delete PVs"; A="add its finalizer"; M="provisioner's metadata"

echo "-- one PV per NFS StorageClass, as csi-provisioner creates it"
SCFILES=("$WORK/rendered.yaml")
if [ "$PRIV" = none ]; then echo "note  PRIVATE_STORAGE_CLASSES=none: kubernetes-private classes not checked"
else SCFILES+=("$PRIV"); fi
yq ea -o json -I0 'select(.kind == "StorageClass" and .provisioner == "nfs.csi.k8s.io")' "${SCFILES[@]}" > "$WORK/scs.jsonl"
[ -s "$WORK/scs.jsonl" ] || { echo "SETUP FAILED: no NFS StorageClasses rendered"; exit 1; }
while IFS= read -r sc; do
  expect_allow "class $(yq -p json '.metadata.name' <<<"$sc")" sc_case "$sc"
done < "$WORK/scs.jsonl"

echo "-- what csi-provisioner does"
R1=$(newid); D1=$(newid); D2=$(newid)
expect_allow "create Retain PV" c "$R1"
expect_allow "create Delete PV (nfs-holocron-fast)" c "$D1" share=/volume1/kubernetes-fast sc=nfs-holocron-fast policy=Delete
# A Delete PV without the finalizer, as the v3 provisioner made them
# (pvc-554a5fa5 on korriban); csi-provisioner v6 always sets it at create.
pv "$D2" share=/volume1/kubernetes-fast sc=nfs-holocron-fast policy=Delete "fin=[]" | kubectl create -f - >/dev/null
expect_allow "remove own finalizer from a Retain PV" fz_drop "pvc-$R1"
# A Bound Delete PV: the claim exists, so the PV binds to it.
kubectl create -f - >/dev/null <<'EOF'
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: real-claim, namespace: default}
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: nfs-holocron-fast
  resources: {requests: {storage: 1Gi}}
EOF
BU=$(kubectl get pvc real-claim -n default -o jsonpath='{.metadata.uid}')
expect_allow "create Delete PV for a real claim" c "$BU" claim=real-claim share=/volume1/kubernetes-fast sc=nfs-holocron-fast policy=Delete
wait_phase "pvc-$BU" Bound
# Take the finalizer off as the admin, so the provisioner's add path runs.
kubectl patch pv "pvc-$BU" --type=strategic -p "{\"metadata\":{\"\$deleteFromPrimitiveList/finalizers\":[\"$FZ\"]}}" >/dev/null
# The patch lib v13 sends to add it: a two-way strategic merge from the cached PV.
expect_allow "add own finalizer to a Bound Delete PV" as_sa patch pv "pvc-$BU" --type=strategic \
  -p "{\"metadata\":{\"\$setElementOrder/finalizers\":[\"kubernetes.io/pv-protection\",\"$FZ\"],\"finalizers\":[\"$FZ\"]}}"
wait_phase "pvc-$D1" Released
expect_deny "remove own finalizer from a Released Delete PV that is not deleting" \
  "add its finalizer" fz_drop "pvc-$D1"
expect_allow "delete a Released Delete PV" as_sa delete pv "pvc-$D1" --wait=false
expect_allow "remove own finalizer from a deleting Released PV" fz_drop "pvc-$D1"
# The 8 PVs BOW-903 unblocks: Delete on a Retain class, Released, already
# deleting; the provisioner deletes them again, then drops its finalizer.
X=$(newid)
pv "$X" share=/volume1/k8s-postgres sc=nfs-holocron-databases policy=Delete | kubectl create -f - >/dev/null
wait_phase "pvc-$X" Released
kubectl delete pv "pvc-$X" --wait=false >/dev/null
expect_allow "delete a deleting Released Delete PV again" as_sa delete pv "pvc-$X" --wait=false
# Once the pv-protection controller has dropped its finalizer, only the
# provisioner's is left, so lib v13's two-way merge sends finalizers: null.
for _ in $(seq 1 30); do
  [ "$(kubectl get pv "pvc-$X" -o jsonpath='{.metadata.finalizers}')" = "[\"$FZ\"]" ] && break; sleep 1
done
[ "$(kubectl get pv "pvc-$X" -o jsonpath='{.metadata.finalizers}')" = "[\"$FZ\"]" ] \
  || { echo "SETUP FAILED: pv-protection never left pvc-$X"; exit 1; }
expect_allow "remove own finalizer from it (finalizers: null)" as_sa patch pv "pvc-$X" --type=strategic -p '{"metadata":{"finalizers":null}}'

echo "-- creates outside the provisioner's shape"
expect_deny "hostPath PV" "$D" raw "${HOSTPATH/probe/evil-hostpath}"
expect_deny "in-tree NFS PV" "$D" raw '{"apiVersion":"v1","kind":"PersistentVolume","metadata":{"name":"evil-intree"},"spec":{"accessModes":["ReadWriteOnce"],"capacity":{"storage":"1Gi"},"nfs":{"server":"holocron.home.cwbtech.net","path":"/volume1/static"}}}'
expect_deny "another driver" "$D" c "$(newid)" driver=csi.san.synology.com
expect_deny "name is not pvc-<uuid> (static data dir)" "$N" c "$(newid)" name=downloads
expect_deny "name uuid differs from claimRef uid" "$N" c "$(newid)" "name=pvc-$(newid)"
expect_deny "subdir not the PV name" "$S" c "$(newid)" subdir=pvc-other
expect_deny "another server" "$S" c "$(newid)" server=10.0.0.9
expect_deny "share outside /volume1" "$S" c "$(newid)" share=/volume2/data
expect_deny "share with a path segment" "$S" c "$(newid)" share=/volume1/kubernetes/..
H=$(newid)
expect_deny "fast PV whose handle deletes on a Retain share" "$S" c "$H" share=/volume1/kubernetes-fast sc=nfs-holocron-fast policy=Delete \
  "handle=holocron.home.cwbtech.net#volume1/k8s-postgres#pvc-$H##"
H=$(newid)
expect_deny "handle with an onDelete field" "$S" c "$H" "handle=holocron.home.cwbtech.net#volume1/kubernetes#pvc-$H##delete"
H=$(newid)
expect_deny "handle with a uuid field" "$S" c "$H" "handle=holocron.home.cwbtech.net#volume1/kubernetes#pvc-$H#$(newid)#"
expect_deny "case-variant Share key" "$S" c "$(newid)" "extra=Share: /volume2/data"
expect_deny "case-variant SubDir key" "$S" c "$(newid)" "extra=SubDir: ../.."
expect_deny "mountOptions volumeAttribute" "$S" c "$(newid)" "extra=mountOptions: nolock"
expect_deny "nodePublishSecretRef" "$S" c "$(newid)" secret=other
expect_deny "Delete policy on a Retain class" "$C" c "$(newid)" policy=Delete
expect_deny "Retain policy on the Delete class" "$C" c "$(newid)" share=/volume1/kubernetes-fast sc=nfs-holocron-fast
expect_deny "fast class on another share" "$C" c "$(newid)" sc=nfs-holocron-fast policy=Delete
expect_deny "other class on the fast share" "$C" c "$(newid)" share=/volume1/kubernetes-fast
expect_deny "class outside nfs-holocron-*" "$C" c "$(newid)" sc=synology-holocron-general
expect_deny "unexpected mount option" "$O" c "$(newid)" mountopt=nolock
expect_deny "Retain class on another class's share" "$C" c "$(newid)" share=/volume1/k8s-postgres
expect_deny "Retain class on a media share root" "$C" c "$(newid)" share=/volume1/media sc=nfs-holocron-databases
expect_deny "without its finalizer" "$M" c "$(newid)" "fin=[]"
expect_deny "claimRef namespace differs from the attributes" "$N" c "$(newid)" claimns=victim
expect_deny "labels" "$M" c "$(newid)" "metax=labels: {x: val}"
expect_deny "ownerReferences" "$M" c "$(newid)" "metax=ownerReferences: [{apiVersion: v1, kind: ConfigMap, name: x, uid: 11111111-1111-1111-1111-111111111111}]"
cy() { local f=$1; shift; pv "$@" | yq "$f" | as_sa create -f -; }
expect_deny "extra annotation" "$M" cy '.metadata.annotations.x = "val"' "$(newid)"
expect_deny "deletion-secret annotation with a value" "$M" cy '.metadata.annotations."volume.kubernetes.io/provisioner-deletion-secret-name" = "s"' "$(newid)"
expect_deny "provisioned-by another driver" "$D" cy '.metadata.annotations."pv.kubernetes.io/provisioned-by" = "x"' "$(newid)"
expect_deny "Block volumeMode" "$M" cy '.spec.volumeMode = "Block"' "$(newid)"
expect_deny "without provisioned-by" "$D" cy 'del(.metadata.annotations."pv.kubernetes.io/provisioned-by")' "$(newid)"
expect_deny "volumeAttributesClassName" "$M" cy '.spec.volumeAttributesClassName = "x"' "$(newid)"
expect_deny "claimRef to another kind" "$M" cy '.spec.claimRef.kind = "Pod"' "$(newid)"
expect_deny "fsType" "$S" cy '.spec.csi.fsType = "ext4"' "$(newid)"
expect_deny "readOnly" "$S" cy '.spec.csi.readOnly = true' "$(newid)"
expect_deny "provisioner identity of another shape" "$S" \
  cy '.spec.csi.volumeAttributes."storage.kubernetes.io/csiProvisionerIdentity" = "x/../.."' "$(newid)"
expect_deny "claim name that isn't a DNS name" "$N" c "$(newid)" "claim=../../arr"
expect_deny "rsize outside the classes' values" "$O" cy '.spec.mountOptions += ["rsize=1"]' "$(newid)"
expect_deny "without nfsvers=4.1" "$O" cy '.spec.mountOptions -= ["nfsvers=4.1"]' "$(newid)"
expect_deny "without hard (soft mount)" "$O" cy '.spec.mountOptions -= ["hard"]' "$(newid)"
expect_deny "its finalizer twice" "$M" c "$(newid)" "fin=[$FZ, $FZ]"
for ref in nodeStageSecretRef controllerPublishSecretRef controllerExpandSecretRef nodeExpandSecretRef; do
  expect_deny "$ref" "$S" cy ".spec.csi.$ref = {\"name\": \"s\", \"namespace\": \"kube-system\"}" "$(newid)"
done
expect_deny "no claimRef" "$N" cy 'del(.spec.claimRef)' "$(newid)"
CN=$(newid)
expect_deny "claim namespace that isn't a DNS label" "$N" cy \
  '.spec.claimRef.namespace = "Bad_NS" | .spec.csi.volumeAttributes."csi.storage.k8s.io/pvc/namespace" = "Bad_NS"' "$CN"
expect_deny "claimRef with another apiVersion" "$M" cy '.spec.claimRef.apiVersion = "evil/v9"' "$(newid)"
expect_deny "claimRef with a fieldPath" "$M" cy '.spec.claimRef.fieldPath = "spec"' "$(newid)"
expect_deny "generateName" "$M" cy '.metadata.generateName = "pvc-"' "$(newid)"
expect_deny "no storageClassName" "$C" cy 'del(.spec.storageClassName)' "$(newid)"
expect_deny "no share attribute" "$S" cy 'del(.spec.csi.volumeAttributes.share)' "$(newid)"
expect_deny "extra finalizer" "$M" c "$(newid)" "fin=[$FZ, x/y]"
expect_deny "nodeAffinity" "$M" c "$(newid)" "specx=nodeAffinity: {required: {nodeSelectorTerms: [{matchExpressions: [{key: x, operator: Exists}]}]}}"

echo "-- updates beyond the provisioner finalizer"
P=pvc-$R1
expect_deny "change reclaimPolicy" "$U" mp "$P" '{"spec":{"persistentVolumeReclaimPolicy":"Delete"}}'
expect_deny "repoint claimRef" "$U" mp "$P" '{"spec":{"claimRef":{"namespace":"evil","name":"take"}}}'
expect_deny "mountOptions" "$U" mp "$P" '{"spec":{"mountOptions":["nolock"]}}'
expect_deny "add label" "$U" mp "$P" '{"metadata":{"labels":{"x":"y"}}}'
expect_deny "change annotation" "$U" mp "$P" '{"metadata":{"annotations":{"x":"y"}}}'
expect_deny "change provisioned-by" "$D" mp "$P" '{"metadata":{"annotations":{"pv.kubernetes.io/provisioned-by":"x"}}}'
expect_deny "strip pv-protection" "$F" as_sa patch pv "$P" --type=strategic -p '{"metadata":{"$deleteFromPrimitiveList/finalizers":["kubernetes.io/pv-protection"]}}'
expect_deny "add another finalizer" "$F" as_sa patch pv "$P" --type=strategic -p '{"metadata":{"finalizers":["x/y"]}}'
expect_deny "add own finalizer to a Retain PV" "$A" fz_add "$P"
expect_deny "add own finalizer to a Delete PV that is not Bound" "$A" fz_add "pvc-$D2"
expect_deny "remove own finalizer from a Bound Delete PV" "$A" fz_drop "pvc-$BU"
pv "$(newid)" name=avail2 share=/volume1/kubernetes-fast sc=nfs-holocron-fast policy=Delete \
  | yq 'del(.spec.claimRef)' | kubectl create -f - >/dev/null
kubectl delete pv avail2 --wait=false >/dev/null
expect_deny "remove own finalizer from a deleting PV that is not Released" "$A" fz_drop avail2
# A deleting PV an admin switched to Retain (a rescue) keeps its finalizer,
# so its name can't be freed and recreated as a Delete PV.
RT=$(newid)
pv "$RT" share=/volume1/kubernetes-fast sc=nfs-holocron-fast policy=Delete | kubectl create -f - >/dev/null
wait_phase "pvc-$RT" Released
kubectl delete pv "pvc-$RT" --wait=false >/dev/null
kubectl patch pv "pvc-$RT" --type=merge -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}' >/dev/null
expect_deny "remove own finalizer from a deleting PV switched to Retain" "$A" fz_drop "pvc-$RT"
expect_deny "finalizer on another driver's PV" "$D" fz_add syn
# A static nfs.csi.k8s.io PV an admin made (no provisioned-by): not the SA's.
pv "$(newid)" name=static-csi share=/volume1/kubernetes-fast sc=nfs-holocron-fast policy=Delete "fin=[]" \
  | yq 'del(.metadata.annotations."pv.kubernetes.io/provisioned-by") | del(.spec.claimRef)' | kubectl create -f - >/dev/null
expect_deny "finalizer on a static NFS CSI PV" "$D" fz_add static-csi
expect_deny "change generateName" "$U" mp "$P" '{"metadata":{"generateName":"evil-"}}'
expect_deny "add ownerReferences" "$U" mp "$P" '{"metadata":{"ownerReferences":[{"apiVersion":"v1","kind":"ConfigMap","name":"x","uid":"11111111-1111-1111-1111-111111111111"}]}}'
expect_deny "add a second copy of its finalizer" "$F" as_sa patch pv "pvc-$BU" --type=json \
  -p "[{\"op\":\"add\",\"path\":\"/metadata/finalizers/-\",\"value\":\"$FZ\"}]"
expect_deny "reclaimPolicy on another driver's PV" "$D" mp syn '{"spec":{"persistentVolumeReclaimPolicy":"Delete"}}'
expect_deny "reclaimPolicy on a static NFS PV" "$D" mp static-nfs '{"spec":{"persistentVolumeReclaimPolicy":"Delete"}}'

# RBAC doesn't grant persistentvolumes/status; grant it here to reach the rule.
kubectl create clusterrole pv-status --verb=get,patch --resource=persistentvolumes/status >/dev/null
kubectl create clusterrolebinding pv-status --clusterrole=pv-status --serviceaccount=kube-system:csi-nfs-controller-sa >/dev/null
expect_deny "patch the status subresource" "subresources" as_sa patch pv "$P" --subresource=status --type=merge -p '{"status":{"phase":"Available"}}'

echo "-- deletes"
expect_deny "delete a Retain NFS PV" "$R" as_sa delete pv "$P" --wait=false
pv "$(newid)" name=avail share=/volume1/kubernetes-fast sc=nfs-holocron-fast policy=Delete \
  | yq 'del(.spec.claimRef)' | kubectl create -f - >/dev/null
expect_deny "delete a Delete PV that is not Released" "$R" as_sa delete pv avail --wait=false
expect_deny "delete another driver's PV" "$D" as_sa delete pv syn --wait=false
expect_deny "delete a static NFS PV" "$D" as_sa delete pv static-nfs --wait=false
expect_deny "delete a static NFS CSI PV" "$D" as_sa delete pv static-csi --wait=false

echo "-- scope: other users are not affected"
expect_allow "admin changes reclaimPolicy" kubectl patch pv syn --type=merge -p '{"spec":{"persistentVolumeReclaimPolicy":"Delete"}}'

echo "-- the metric alert NfsCsiControllerWriteDenied reads"
if kubectl get --raw /metrics | grep -E '^apiserver_validating_admission_policy_check_total\{' \
  | grep 'enforcement_action="deny"' | grep -q "policy=\"$POLICY\""; then
  echo "ok    apiserver_validating_admission_policy_check_total{policy=$POLICY,enforcement_action=deny}"
else echo "FAIL  no deny series for $POLICY in apiserver metrics"; FAIL=1; fi

[ "$FAIL" = 0 ] && echo "PASS" || { echo "FAILED"; exit 1; }
