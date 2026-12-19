# Helpers for tests that need a throwaway k3s cluster in Docker. Source it; it sets nothing on its own.
# usage: . scripts/lib/k3s.sh; k3s_start <container>; kc get nodes; ...

# The version the prod node runs (kubectl get nodes: v1.35.9+k3s1).
K3S_IMAGE=${K3S_IMAGE:-rancher/k3s:v1.35.9-k3s1}
K3S_NAME=

k3s_start() {
  K3S_NAME=$1
  docker pull "$K3S_IMAGE" >/dev/null 2>&1 || { sleep 5; docker pull "$K3S_IMAGE" >/dev/null; }
  docker run -d --name "$K3S_NAME" --privileged --tmpfs /run --tmpfs /var/run \
    -e K3S_KUBECONFIG_MODE=644 "$K3S_IMAGE" server \
    --disable=traefik --disable=servicelb --disable=metrics-server --disable=local-storage >/dev/null
  for _ in $(seq 1 120); do
    if docker exec "$K3S_NAME" kubectl wait --for=condition=Ready node --all --timeout=2s >/dev/null 2>&1 &&
      docker exec "$K3S_NAME" kubectl -n kube-system rollout status deploy/coredns --timeout=2s >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  docker logs "$K3S_NAME" 2>&1 | tail -20 >&2
  echo "FAIL: k3s did not become ready" >&2
  return 1
}

kc() { docker exec "$K3S_NAME" kubectl "$@"; }
kc_stdin() { docker exec -i "$K3S_NAME" kubectl "$@"; }

k3s_stop() { [ -z "$K3S_NAME" ] || docker rm -f -v "$K3S_NAME" >/dev/null 2>&1 || true; }
