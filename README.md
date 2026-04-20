# aws-open-ocp-argo

GitOps repo for the OpenShift cluster installed from [`AWS-Open-OCP`](../AWS-Open-OCP). The base install + OpenShift GitOps + ACM come from that repo; this repo owns **everything else** — cluster mods, shared operator subscriptions, and opt-in demo apps — driven by Argo CD running on the cluster.

## Layout

```
bootstrap/        One-shot: AppProject + root app-of-apps + RBAC (+ repo secret).
apps/             Child Applications the root app syncs: cluster-config, operators.
cluster-config/   Always-on cluster-wide mods. Currently empty.
operators/        Always-on shared operators (Subscriptions / OperatorGroups). Currently empty.
demos/            Opt-in demos. One directory per demo; applied manually.
```

See [`demos/README.md`](demos/README.md) for the per-demo workflow.

## Bootstrap (one time, per cluster)

Assumes the cluster from `AWS-Open-OCP/` is up and `post-install.sh` has installed OpenShift GitOps.

1. **Create a GitHub deploy key** on this repo so Argo can clone it:
   ```sh
   ssh-keygen -t ed25519 -f /tmp/argo-deploy -N '' -C 'argo@aws-open-ocp'
   # Add /tmp/argo-deploy.pub as a Deploy Key (read-only) on the GitHub repo.
   ```

2. **Wire the private key into `bootstrap/repo-secret.yaml`** (gitignored):
   ```sh
   cp bootstrap/repo-secret.yaml.example bootstrap/repo-secret.yaml
   # Paste the contents of /tmp/argo-deploy into the sshPrivateKey field.
   # Then uncomment the `- repo-secret.yaml` line in bootstrap/kustomization.yaml.
   ```

3. **Apply the bootstrap**:
   ```sh
   export KUBECONFIG=../AWS-Open-OCP/auth/kubeconfig
   oc apply -k bootstrap/
   ```

4. **Verify**:
   ```sh
   oc -n openshift-gitops get appproject aws-open-ocp
   oc -n openshift-gitops get applications
   ```
   Expect `root`, `cluster-config`, and `operators` Applications to show `Synced` / `Healthy`. The `cluster-config` and `operators` apps will be `Synced` with zero resources until you add files to those directories — this is expected.

From here on, anything committed under `cluster-config/` or `operators/` auto-syncs to the cluster. Demos stay manual — see `demos/README.md`.

## Adding cluster-config or operators

1. Drop the YAML into `cluster-config/` (or `operators/<name>/`).
2. Add the filename (or subdirectory) to the relevant `kustomization.yaml`.
3. `git commit && git push`. Argo picks it up within ~3 minutes, or force with:
   ```sh
   oc -n openshift-gitops annotate application cluster-config \
     argocd.argoproj.io/refresh=hard --overwrite
   ```

## Argo conventions in this repo

- Every `Application` lives in the `openshift-gitops` namespace, uses `project: aws-open-ocp`, targets `https://kubernetes.default.svc`, and has `syncPolicy.automated: {prune: true, selfHeal: true, allowEmpty: true}` with `CreateNamespace=true`.
- The `AppProject` is deliberately permissive (cluster-admin RBAC via a ClusterRoleBinding in `bootstrap/`). Tighten per-demo projects later if any demo grows untrusted.
- Private repo auth is SSH-based via a GitHub deploy key stored in the `private-repo` Secret (`argocd.argoproj.io/secret-type: repository`).
