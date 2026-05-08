# _template

Copy this directory to `demos/<your-demo-name>/` and edit in place. See [../README.md](../README.md) for the per-demo workflow.

## What to change

- `application.yaml` — set `metadata.name` and `spec.source.path` to your demo's name.
- `manifests/namespace.yaml` — rename the namespace.
- `manifests/kustomization.yaml` — add the files you want Argo to sync.
- `manifests/operators/` — add operator Subscriptions the demo needs (see `rhoai-demo` or `netobserv-demo` for examples). Use `argocd.argoproj.io/sync-wave: "-5"` annotations so operators install before demo resources.
- This `README.md` — describe the demo, its prerequisites (required operators), and how to validate it's working.
