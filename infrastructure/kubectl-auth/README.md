# kubectl sign-in with Authentik

kubectl signs in through Authentik instead of a client certificate. Two contexts on the laptop:

- `default` (after the certificate is removed): everyday, read-only, Ops group. Tokens last 10 minutes and refresh silently.
- `prod-admin`: cluster-admin, `kubectl-admins` group. A passkey is asked for every new token (15 minutes, no refresh). Deny any passkey prompt you did not start.

k3s trusts both Authentik applications through an `AuthenticationConfiguration` file. The API stays reachable only over WireGuard.

## What is where

| Path | Purpose |
| --- | --- |
| `apps/prod/authentik/blueprints/kubectl/` | Both OAuth providers and applications, the admin passkey flow, the `kubectl-admins` group. |
| `kubectl-view-extra.clusterrole.yaml` | Read access beyond `view`: nodes, volumes, and the CRDs in use. Never secrets. |
| `authentik.clusterrolebindings.yaml` | Binds `authentik-view:Ops` to `view` and the extra role, `authentik-admin:kubectl-admins` to `cluster-admin`. |
| `node/authentication-config.yaml` | The file k3s reads. Flux does not apply it; you install it on the node. |
| `scripts/test-kubectl-auth.sh` | End-to-end test: Authentik, Postgres and k3s in Docker. |

Usernames and groups carry a prefix per application (`authentik-view:`, `authentik-admin:`), so they cannot match `system:` names, and a token from one application never carries the other's group.

The node file sets `anonymous: enabled: false` on purpose: once k3s is given an authentication file it stops passing `--anonymous-auth=false`.

## Install

Run from the repo root on the laptop. The node steps need sudo on the node.

Before starting: the Authentik passkey change is live with two passkeys enrolled, emergency access to the node is tested (`ssh prod-node`, then `sudo k3s kubectl get nodes`), and the plaintext credentials that `view` could read in Deployments and HelmRelease values have moved into Secrets. The old ReplicaSets keep the previous values, which `view` can also read, so clear them too. This branch does not merge until that credentials change is live and checked.

1. After this merges, Flux applies the RBAC and Authentik loads the blueprint. Add yourself directly to the `kubectl-admins` group in Authentik (nested membership does not count). Both must print 200 when run on the node:

   ```sh
   for a in kubectl kubectl-admin; do
     curl -s -o /dev/null -w '%{http_code}\n' https://OAUTH_HOST/application/o/$a/.well-known/openid-configuration
   done
   ```

2. Copy the file to the node. This repo keeps the Authentik hostname encrypted, so it is filled in here:

   ```sh
   H=$(kubectl --context default -n default get ingress authentik-server -o jsonpath='{.spec.rules[0].host}')
   sed "s/OAUTH_HOST/$H/" infrastructure/kubectl-auth/node/authentication-config.yaml |
     ssh prod-node 'cat > ~/authentication-config.yaml'
   ```

3. Install it on the node. Stop if the first command prints anything: existing API server arguments have to be merged by hand. The last command must print 401. Avoid the even-hour database backups; the API is down while k3s restarts.

   ```sh
   sudo grep -rsnE 'kube-apiserver-arg|oidc-|anonymous-auth' /etc/rancher/k3s/config.yaml /etc/rancher/k3s/config.yaml.d /etc/systemd/system/k3s.service
   sudo install -o root -g root -m 600 ~/authentication-config.yaml /etc/rancher/k3s/authentication-config.yaml
   sudo mkdir -p /etc/rancher/k3s/config.yaml.d
   printf 'kube-apiserver-arg+:\n  - authentication-config=/etc/rancher/k3s/authentication-config.yaml\n' |
     sudo tee /etc/rancher/k3s/config.yaml.d/60-authentication.yaml
   sudo systemctl restart k3s
   sudo k3s kubectl get --raw /readyz
   curl -sk -o /dev/null -w '%{http_code}\n' https://127.0.0.1:6443/version
   ```

4. Add the contexts on the laptop, in the same shell as step 2 so `$H` is set. `add` takes the user name, the client id, the loopback port, then any extra kubelogin flags. The full plugin path matters: commands run over SSH do not have Homebrew on their `PATH`.

   ```sh
   brew install kubelogin
   cp -p ~/.kube/config ~/.kube/config.before-oidc
   add() {
     local user=$1 id=$2 port=$3; shift 3
     local args=(get-token "--oidc-issuer-url=https://$H/application/o/$id/" "--oidc-client-id=$id"
       --oidc-pkce-method=S256 "--listen-address=127.0.0.1:$port"
       "--oidc-redirect-url=http://127.0.0.1:$port/" "--oidc-extra-scope=$id" "$@")
     kubectl config set-credentials "$user" --exec-api-version=client.authentication.k8s.io/v1 \
       --exec-interactive-mode=Never --exec-command=/opt/homebrew/bin/kubectl-oidc_login "${args[@]/#/--exec-arg=}"
   }
   add prod-view kubectl 18000 --oidc-extra-scope=offline_access --token-cache-storage=disk
   add prod-admin kubectl-admin 18001 --token-cache-storage=keyring
   kubectl config set-context prod-view --cluster=default --user=prod-view
   kubectl config set-context prod-admin --cluster=default --user=prod-admin
   ```

5. Test while the certificate still works:

   - `kubectl --context prod-view get nodes` works, and `kubectl --context prod-view auth can-i get secrets -A` says no.
   - After 11 minutes it works again with no browser prompt, including through `ssh laptop`.
   - `kubectl --context prod-admin auth can-i '*' '*'` asks for a passkey, then says yes. After 16 minutes it asks again.
   - Through `ssh laptop`, `prod-admin` returns nothing without a passkey.

6. After a few days of normal use, make the everyday context the default and drop the certificate from the kubeconfig:

   ```sh
   kubectl config set-context default --user=prod-view
   kubectl config delete-user default
   kubectl config delete-context prod-view
   rm ~/.kube/config.before-oidc ~/.kube/config-prod
   ```

   Removing it from the kubeconfig does not revoke it; the certificate stays valid until it expires.

## Test

```sh
bash scripts/test-kubectl-auth.sh
```

Needs Docker, `yq`, `kustomize` and `openssl`. It uses the pinned Authentik and Postgres images and `rancher/k3s` at the cluster's version, with the real blueprint, RBAC and node file. Only the issuer host and a test CA differ. It signs in with a software passkey and prints `PASS: <case>` per case.

## While Authentik is down

- Tokens already issued keep working until they expire, provided k3s has already fetched the signing keys. No new sign-ins and no refreshes.
- If k3s starts while Authentik is down, it starts normally, every Authentik token gets 401, and it retries the issuer every 10 seconds or so.
- Service accounts, Flux and the node's own credentials do not depend on Authentik. To fix Authentik, use `ssh prod-node` and `sudo k3s kubectl`.

## Background agents

Agents run `kubectl --context default`, which is read-only. A refresh token lasts 7 days from when it was issued and is renewed only if it is used in its last day, so an agent that sits idle through that day loses it. Then a browser tab opens on the laptop and the command waits for sign-in, then fails. Anything that needs writes, `exec`, `port-forward` or `flux reconcile` has to be run by hand with `--context prod-admin`.

## Roll back

- **Sign-in misbehaves, API is up:** use the node (`sudo k3s kubectl`), or the old certificate while it is still in the kubeconfig. Setting `jwt: []` in `/etc/rancher/k3s/authentication-config.yaml` turns sign-in off without a restart; keep the `anonymous` block.
- **k3s will not start** (a bad file stops it at startup; on a live reload it keeps the old config):

  ```sh
  sudo rm /etc/rancher/k3s/config.yaml.d/60-authentication.yaml
  sudo systemctl restart k3s
  ```

- **Removing this from git:** Authentik keeps objects whose blueprint entries disappear, so set them to `state: absent` first.
