# _template

Copy this directory to `demos/<your-demo-name>/` and edit in place. See [../README.md](../README.md) for the per-demo workflow.

## What to change

- `application.yaml` — set `metadata.name` and `spec.source.path` to your demo's name.
- `manifests/namespace.yaml` — rename the namespace.
- `manifests/kustomization.yaml` — add the files you want Argo to sync.
- This `README.md` — describe the demo, its prerequisites (required operators), and how to validate it's working.
