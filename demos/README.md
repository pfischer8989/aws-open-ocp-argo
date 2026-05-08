# Demos

Each subdirectory here is an independently deployable demo. Demos are **opt-in**: nothing in this directory is picked up automatically. You apply a demo's `Application` CR only when you want that demo live, and delete it to tear it down.

## Add a new demo

```sh
cp -r demos/_template demos/<demo-name>
# Edit demos/<demo-name>/application.yaml:
#   - metadata.name:       <demo-name>
#   - spec.source.path:    demos/<demo-name>/manifests
# Edit demos/<demo-name>/manifests/namespace.yaml and anything else in manifests/
git add demos/<demo-name>
git commit -m "demos: add <demo-name>"
git push
```

## Deploy a demo

```sh
oc apply -f demos/<demo-name>/application.yaml
oc -n openshift-gitops get application <demo-name>
```

## Tear down a demo

```sh
oc delete -f demos/<demo-name>/application.yaml
```

Because the Application's `syncPolicy.automated.prune: true` is set, deleting the Application removes every resource Argo synced for that demo.

## Layout contract

```
demos/<demo-name>/
├── README.md              # What the demo does, prerequisites, validation
├── application.yaml       # Argo Application CR — apply/delete manually
└── manifests/             # What Argo syncs
    ├── kustomization.yaml
    ├── operators/         # Demo-specific operator Subscriptions (sync-wave -5)
    │   └── <operator>/
    │       ├── kustomization.yaml
    │       ├── namespace.yaml
    │       ├── operatorgroup.yaml
    │       └── subscription.yaml
    └── <resources>.yaml
```

Each demo bundles its own operator Subscriptions under `manifests/operators/`. Sync-wave annotations (`-5`) ensure operators install before demo resources that depend on their CRDs.

The `application.yaml` file is intentionally **not** referenced from `manifests/kustomization.yaml` — only the resources Argo should manage live inside `manifests/`.
