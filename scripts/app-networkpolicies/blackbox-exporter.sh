# The blackbox exporter's NetworkPolicy checks, with stand-in pods that carry the live labels.
# usage: sourced by scripts/test-app-networkpolicies.sh, which defines the helpers
# shellcheck shell=bash disable=SC2154

bb_policy=apps/base/blackbox-exporter/blackbox-exporter.networkpolicy.yaml
bb="app.kubernetes.io/name=prometheus-blackbox-exporter app.kubernetes.io/instance=blackbox-exporter"
# shellcheck disable=SC2086
standin blackbox-exporter default "9115" $bb
standin prometheus default - app.kubernetes.io/name=prometheus operator.prometheus.io/name=kube-prometheus-stack-prometheus
standin bb-other-app default - app.kubernetes.io/name=other-app
# A Traefik pod publishing 443 on the node, as the prod DaemonSet does.
kc_stdin apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: traefik-hostport
  namespace: kube-system
  labels:
    k8s-app: traefik-ingress-lb
spec:
  containers:
    - name: c
      image: $busybox
      imagePullPolicy: IfNotPresent
      command: ["sh", "-c", "while true; do echo ok | nc -l -p 443; done"]
      ports:
        - containerPort: 443
          hostPort: 443
YAML
wait_ready blackbox-exporter:default prometheus:default bb-other-app:default traefik-hostport:kube-system
bb_ip=$(ip_of blackbox-exporter default)
node_ip=$(kc -n kube-system get pod traefik-hostport -o jsonpath='{.status.hostIP}')

echo "INFO - before the policy: another pod reaches the exporter and the exporter reaches a private pod"
allow bb-other-app default "$bb_ip" 9115 "another pod -> exporter:9115 before the policy"
allow blackbox-exporter default "$unrelated_ip" 443 "exporter -> a private pod:443 before the policy"
apply_policy "$bb_policy"
wait_enforced "$bb_ip" 9115

echo "INFO - blackbox exporter"
allow prometheus default "$bb_ip" 9115 "prometheus -> exporter:9115"
deny bb-other-app default "$bb_ip" 9115 "another pod -> exporter:9115"
deny unrelated default "$bb_ip" 9115 "unrelated -> exporter:9115"
deny traefik kube-system "$bb_ip" 9115 "traefik -> exporter:9115"
deny prometheus default "$bb_ip" 8080 "prometheus -> exporter:8080"
kc -n default exec blackbox-exporter -- nslookup kubernetes.default.svc.cluster.local >/dev/null 2>&1 || fail "the exporter's DNS was refused"
allow blackbox-exporter default "$traefik_ip" 443 "exporter -> traefik pod:443"
allow blackbox-exporter default "$node_ip" 443 "exporter -> the node's address:443 (Traefik's hostPort)"
deny blackbox-exporter default "$traefik_ip" 80 "exporter -> traefik:80"
deny blackbox-exporter default "$unrelated_ip" 443 "exporter -> a private pod:443"
deny blackbox-exporter default "$unrelated_ip" 8080 "exporter -> a private pod:8080"
deny blackbox-exporter default "$pub_ip" 443 "exporter -> a public host:443"
deny blackbox-exporter default "$pub_ip" 80 "exporter -> a public host:80"
echo "PASS blackbox-exporter"

echo "INFO - after deleting the policy the other pod connects again"
delete_policy "$bb_policy"
allow_after bb-other-app default "$bb_ip" 9115 "another pod -> exporter:9115"
allow_after blackbox-exporter default "$pub_ip" 443 "exporter -> a public host:443"
echo "PASS blackbox-exporter rollback"
