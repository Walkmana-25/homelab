# Tailscale Kubernetes Operator

Last reviewed: 2026-12-31

The cluster runs the [Tailscale Kubernetes Operator](https://tailscale.com/docs/kubernetes-operator) so workloads can be exposed to the tailnet privately, without touching the public Cloudflare Tunnel ingress (`*.lapis-dev.work`).

## Layout

`argocd/k3s/apps/infrastructure/tailscale/` contains two Argo CD Applications:

| Application | Sync wave | Source | Purpose |
| --- | --- | --- | --- |
| `tailscale` | 1 | Helm chart `tailscale-operator` 1.106.6 (`https://pkgs.tailscale.com/helmcharts`) | Operator Deployment, RBAC, `tailscale` IngressClass, `tailscale.com` CRDs |
| `tailscale-proxies` | 2 | kustomize `proxies/` | `ProxyClass` `default` and `ProxyGroup` `ingress` (2 replicas) |

The proxies Application must sync after the operator because the `tailscale.com` CRDs only exist once the chart is installed. Both are rendered by the parent `infrastructure` Application; see `repository-guide.md` for the app-of-apps layout.

The operator authenticates to the tailnet with an OAuth client. Credentials live in the `operator-oauth` Secret (keys `client_id`, `client_secret`) in the `tailscale` namespace, created from `operator-oauth-sealed-secret.yaml`. They are never passed through Helm values, which would commit them in plaintext.

## One-time tailnet setup

Before the operator can join the tailnet:

1. In the [ACL policy file](https://console.tailscale.com/admin/acls/file), add to `tagOwners`:

   ```json
   "tagOwners": {
     "tag:k8s-operator": [],
     "tag:k8s": ["tag:k8s-operator"]
   }
   ```

   `tag:k8s-operator` owns `tag:k8s`, so the operator can tag the proxy devices it creates.

   In the same policy file, also add `autoApprovers` so `tag:k8s` proxies can advertise the Tailscale Services the operator creates for HA ingress (without it the service stays pending and no certificate is issued):

   ```json
   "autoApprovers": {
     "services": {
       "tag:k8s": ["tag:k8s"]
     }
   }
   ```

   Tailnet devices also need a grant reaching `svc:<name>` (e.g. `{"src": ["autogroup:member"], "dst": ["svc:litellm"], "ip": ["*"]}`) unless an existing accept-all ACL already covers it.

2. In [Trust credentials](https://console.tailscale.com/admin/settings/trust-credentials), create an OAuth client with `write` scope on `General/Services`, `Devices/Core`, and `Keys/Auth Keys`. Assign **only** `tag:k8s-operator` as the client tag — do not also select `tag:k8s`. Note the client ID and secret.

   > **Note:** auth key tags must exactly match the OAuth client's tags or be owned by them. A client tagged with both `tag:k8s-operator` and `tag:k8s` cannot mint the operator's single-tag auth key and the operator crash-loops with `requested tags [tag:k8s-operator] are invalid or not permitted (400)`. `tag:k8s` is delegated to proxies through tag ownership (`tag:k8s` is owned by `tag:k8s-operator` in `tagOwners`), so the client never needs it directly.

3. Seal the credentials into the repository (run from the repo root; the `tailscale` namespace does not need to exist yet):

   ```bash
   kubectl create secret generic operator-oauth -n tailscale \
     --from-literal=client_id='<OAUTH_CLIENT_ID>' \
     --from-literal=client_secret='<OAUTH_CLIENT_SECRET>' \
     --dry-run=client -o yaml \
   | kubeseal --controller-name sealed-secrets-controller \
       --controller-namespace kube-system --format yaml \
     > argocd/k3s/apps/infrastructure/tailscale/operator-oauth-sealed-secret.yaml
   ```

   `--controller-name sealed-secrets-controller` is required because the chart sets `fullnameOverride: sealed-secrets-controller` (`argocd/k3s/apps/infrastructure/sealed-secrets/application.yaml`).

## Exposed services

| Service | Tailnet address | Tailscale Service tags | Manifest |
| --- | --- | --- | --- |
| LiteLLM | `https://litellm.taild7790b.ts.net` | `tag:k8s`, `tag:vm`, `tag:svc` | `argocd/k3s/apps/application/litellm/tailscale-ingress.yaml` |
| MeTube | `https://metube.taild7790b.ts.net` | `tag:k8s`, `tag:svc` | `k8s/apps/metube/tailscale-ingress.yaml` |
| RustXNG | `https://rustxng.taild7790b.ts.net` | `tag:k8s`, `tag:vm`, `tag:svc` | `k8s/apps/rustxng/tailscale-ingress.yaml` |

LiteLLM uses its tailnet address as the configured default origin
(`PROXY_BASE_URL`). The Tailscale Ingress routes directly to the LiteLLM
Service, so tailnet users retain full UI access. Access through
`litellm.lapis-dev.work` is proxied over the tailnet by an external NGINX
instance managed outside this repository. That external server must allow only
`/`, `/v1` and its subpaths, and `/mcp` and its subpaths; all other paths must
return 403.

For the external NGINX server, define this `map` in the `http` context:

```nginx
map $uri $litellm_api_path_allowed {
    default 0;
    / 1;
    ~^/(v1|mcp)(/|$) 1;
}
```

Then add this guard inside the `server` block for `litellm.lapis-dev.work`:

```nginx
if ($litellm_api_path_allowed = 0) {
    return 403;
}
```

For HA ingress through a `ProxyGroup`, the operator creates a Tailscale Service (`svc:<host>`) per `Ingress` and tags it `tag:k8s` by default. The `tailscale.com/tags` annotation on the `Ingress` replaces the default tags, so list every tag the service needs explicitly (LiteLLM uses `tag:k8s,tag:vm` to keep the default `tag:k8s` and add `tag:vm`). The operator's OAuth client must be a `tagOwner` of every tag used (for example `"tag:vm": ["tag:k8s-operator"]` in `tagOwners`). A service tag also needs the `ProxyGroup` tag in `autoApprovers.services` (for example `"tag:vm": ["tag:k8s"]`), and grants can target either `svc:<name>` or the shared tag. The operator applies tags when the Tailscale Service is first created; if you change the annotation on an existing `Ingress`, recreate it (or the Tailscale Service) for the new tags to take effect.

## Exposing a workload to the tailnet

The operator creates ingress proxies that forward tailnet traffic to Kubernetes `Services`. Pick the layer that matches the workload:

### Layer 7 (HTTP/HTTPS)

Add an `Ingress` with `ingressClassName: tailscale` to the application's kustomize overlay:

```yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: my-app
  annotations:
    tailscale.com/hostname: my-app # optional MagicDNS name override
spec:
  ingressClassName: tailscale
  rules:
    - host: my-app
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: my-app
                port:
                  number: 80
```

The operator assigns a MagicDNS name (`<host>.<tailnet>.ts.net` or the `tailscale.com/hostname` value) and provisions a Let's Encrypt certificate automatically. HTTPS must be enabled in the tailnet DNS settings. Let's Encrypt rate limits apply to certificate issuance.

### Layer 3 (TCP/UDP)

Annotate the `Service`:

```yaml
metadata:
  annotations:
    tailscale.com/expose: "true"
    tailscale.com/hostname: my-db # optional
```

or set `spec.type: LoadBalancer` with `spec.loadBalancerClass: tailscale`. Tailnet devices reach the service at its tailnet IP; traffic is encrypted by WireGuard, so application-level TLS is unaffected.

### High availability

Add `tailscale.com/proxy-group: ingress` to the `Ingress` or `Service` to route through the 2-replica `ProxyGroup` in `proxies/proxygroup.yaml` instead of a standalone single-replica proxy. Services without the annotation still work; they just get a dedicated proxy pod.

## Verification

After merging to `main` (Argo CD syncs automatically):

```bash
kubectl -n tailscale get pods
kubectl get proxyclass,proxygroup
kubectl -n tailscale logs deploy/operator | tail -50
```

In the admin console, the Machines page should show a `tailscale-operator` device tagged `tag:k8s-operator`, plus `k8s-ingress-0`/`k8s-ingress-1` once the ProxyGroup reconciles.

## Rollback

Remove the `tailscale` entry from `argocd/k3s/apps/infrastructure/kustomization.yaml` (or delete the Applications) and let Argo prune. The `tailscale.com` CRDs are cluster-scoped and may remain after the Applications are deleted; remove them manually if a full uninstall is required. Revoke the OAuth client in the admin console if the credentials are compromised.
