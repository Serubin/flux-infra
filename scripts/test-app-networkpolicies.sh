#!/usr/bin/env bash

# Runs each app's NetworkPolicy checks (scripts/app-networkpolicies/*.sh) in one k3s container of the prod version.
# usage: scripts/test-app-networkpolicies.sh   (needs docker, yq)

set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
# shellcheck source=lib/k3s.sh
. scripts/lib/k3s.sh

run_id="netpol-$$"
pub_net="$run_id-pub"
pub_srv="$run_id-public"
tmp=$(mktemp -d)
cleanup() {
  k3s_stop
  docker rm -f "$pub_srv" >/dev/null 2>&1 || true
  docker network rm "$pub_net" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

shopt -s nullglob
apps=(scripts/app-networkpolicies/*.sh)
[ "${#apps[@]}" -gt 0 ] || fail "no app checks in scripts/app-networkpolicies/"

busybox=busybox:1.37
docker pull "$busybox" >/dev/null 2>&1 || { sleep 5; docker pull "$busybox" >/dev/null; }

# A documentation range (TEST-NET-2) stands in for the public internet: it is outside every excluded range.
docker network create --subnet 198.51.100.0/24 "$pub_net" >/dev/null
ports="80 443 465 587 6443 25 8080"
docker run -d --name "$pub_srv" --network "$pub_net" --ip 198.51.100.10 "$busybox" sh -c '
  for p in '"$ports"'; do (while true; do echo ok | nc -l -p $p; done) & done; wait' >/dev/null
pub_ip=198.51.100.10

k3s_start "$run_id-k3s"
docker network connect "$pub_net" "$K3S_NAME"
docker save "$busybox" | docker exec -i "$K3S_NAME" ctr -n k8s.io images import - >/dev/null

# standin <name> <namespace> <listen ports|-> <label k=v>...: a busybox pod with the live labels that listens on the ports.
# With PROBE_PORT set the pod gets a kubelet TCP readiness probe on that port.
standin() {
  local name=$1 ns=$2 listen=$3
  shift 3
  local labels="" l
  for l in "$@"; do labels="$labels
    ${l%%=*}: \"${l#*=}\""; done
  local probe=""
  [ -z "${PROBE_PORT:-}" ] || probe="
      readinessProbe:
        tcpSocket:
          port: $PROBE_PORT
        periodSeconds: 2"
  local cmd="sleep 36000"
  [ "$listen" = - ] || cmd="for p in $listen; do (while true; do echo ok | nc -l -p \$p; done) & done; wait"
  kc_stdin apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $name
  namespace: $ns
  labels:$labels
spec:
  containers:
    - name: c
      image: $busybox
      imagePullPolicy: IfNotPresent
      command: ["sh", "-c", "$cmd"]$probe
YAML
}
ip_of() { kc -n "$2" get pod "$1" -o jsonpath='{.status.podIP}'; }

# probe <from-pod> <from-ns> <to-host> <port>: succeeds when a TCP connection completes.
probe() { kc -n "$2" exec "$1" -- sh -c "echo | nc -w 2 $3 $4 >/dev/null 2>&1" 2>/dev/null; }

pass=0
allow() { # from ns host port label
  local n
  for n in 1 2 3; do
    probe "$1" "$2" "$3" "$4" && { pass=$((pass + 1)); return 0; }
    sleep 2
  done
  fail "expected $5 to connect"
}
deny() {
  probe "$1" "$2" "$3" "$4" && fail "expected $5 to be refused"
  pass=$((pass + 1))
  return 0
}

# wait_ready <name:namespace>...
wait_ready() {
  local p
  for p in "$@"; do
    kc -n "${p#*:}" wait --for=condition=Ready "pod/${p%%:*}" --timeout=120s >/dev/null || fail "${p%%:*} did not become ready"
  done
}
apply_policy() { yq 'select(.kind == "NetworkPolicy")' "$1" | kc_stdin apply -f - >/dev/null; }
delete_policy() { yq 'select(.kind == "NetworkPolicy")' "$1" | kc_stdin delete -f - >/dev/null; }
# wait_enforced <ip> <port>: returns once the unrelated pod is refused there.
wait_enforced() {
  for _ in $(seq 1 60); do probe unrelated default "$1" "$2" || return 0; sleep 2; done
  fail "the policies were never enforced"
}
allow_after() { for _ in $(seq 1 30); do probe "$1" "$2" "$3" "$4" && return 0; sleep 2; done; fail "expected $5 to connect after the policies were deleted"; }

echo "INFO - shared stand-in pods"
standin traefik kube-system "80 443" k8s-app=traefik-ingress-lb
standin unrelated default "80 443 8080" app=unrelated
wait_ready traefik:kube-system unrelated:default
traefik_ip=$(ip_of traefik kube-system)
unrelated_ip=$(ip_of unrelated default)
# Controls: a refusal means nothing unless the port is listening.
for port in 443 8080; do allow traefik kube-system "$unrelated_ip" "$port" "traefik -> the private pod:$port"; done

for app in "${apps[@]}"; do
  # shellcheck source=/dev/null
  . "$app"
done

echo "All app NetworkPolicy checks passed ($pass probes)."
