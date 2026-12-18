---
name: gitops-argocd
description: The user's rules for GitOps with Argo CD - repo layout with a folder per environment (or a branch per environment), app-of-apps, sync waves and the Application health check they need, AppProjects, promoting one image digest from dev to prod, gating prod on dev with PostSync tests and notifications, rolling back with git revert, and verifying image signatures at admission with Kyverno. Use this whenever the user works with Argo CD Applications, AppProjects or ApplicationSets, kustomize overlays per environment, promotion between clusters, a deploy stuck in OutOfSync/Progressing/Degraded, rollbacks, or Kyverno image signature policies.
---

# GitOps with Argo CD

Git says what runs; the cluster pulls it. A deploy is a commit, a rollback is a revert, and nobody runs `kubectl apply` on a shared cluster. `cicd-github-actions` covers how the digest gets into Git.

**Tested on a local kind cluster** (Argo CD 3.6, Kyverno 1.20): waves, self-management, the signature check, PostSync tests, notifications and rollback. Not yet on a cloud cluster, so say so when you rely on it.

## Layout

```
gitops/bootstrap/root-<env>.yaml      the one Application applied by hand, per cluster
gitops/apps/                          app-of-apps, a Helm chart: one template per child Application,
                                      values.yaml for all, values-<env>.yaml for what differs
gitops/projects/                      AppProjects
gitops/platform/<tool>/               shared values and config of each tool
gitops/clusters/<env>/<tool>.yaml     only what differs on that cluster
gitops/workloads/<app>/base           the app
gitops/workloads/<app>/overlays/<env> hostname, replicas and the image digest of that env
```

- **One copy, small per-env files.** A copy of the whole tree per cluster drifts, and nobody knows which differences are on purpose.
- **One Argo CD per cluster**, syncing only itself. A central one needs access to every cluster's API server; use it only if the user asks for one UI.

## Folder or branch per environment

| | Folder (default) | Branch |
|---|---|---|
| Argo CD in prod follows | `main`, `overlays/prod` | `env/prod` |
| Release to prod | merge a one-line PR | merge `env/dev` into `env/prod` |
| Roll back | revert on `main` | revert on `env/prod` |
| Watch out | a change to `base/`, `platform/` or `apps/` hits dev and prod at once | branches drift apart |

- The project's existing choice wins. Don't convert one into the other unasked.
- **Folders:** the digest is in `overlays/dev` **and** `overlays/prod`, never in `base/` or a shared overlay, or a dev deploy is a prod deploy. Try a risky shared change in `clusters/dev` or `overlays/dev` first, then move it to the shared file.
- **Branches:** set `targetRevision` in `values-<env>.yaml` too. The root's own `targetRevision` doesn't reach its children, so without it prod's child apps follow `main`. Promote with a merge commit; a squash makes the branches diverge. Protect both branches.

## Applications

- Root has automated sync and **no** `resources-finalizer`: deleting it must not uninstall the platform. Children have the finalizer, so removing a template removes the tool.
- Bootstrap by applying only the root Application and its AppProject. Applying everything at once ignores the waves.
- `automated: { prune: true, selfHeal: true }` on everything, so a manual change on the cluster is put back.
- `retry: { limit: 5, refresh: true }`. Without `refresh`, a failed sync keeps retrying the bad commit for about 5 minutes before Argo CD looks at your revert.
- Render before pushing: `helm template gitops/apps -f gitops/apps/values-<env>.yaml`, and diff dev against prod.
- **Waves:** `-1` Argo CD and AppProjects, `0` controllers with their CRDs, `1` config that uses those CRDs, `2` workloads. The value is a quoted string.
- **Waves between Applications only wait with a health check.** Argo CD doesn't assess a child Application's health by default, so add this under `configs.cm` in its values, or wave 1 starts while wave 0 is still pulling images:

  ```yaml
  resource.customizations.health.argoproj.io_Application: |
    hs = {}
    hs.status = "Progressing"
    hs.message = ""
    if obj.status ~= nil and obj.status.health ~= nil then
      hs.status = obj.status.health.status
      if obj.status.health.message ~= nil then
        hs.message = obj.status.health.message
      end
    end
    return hs
  ```
- A tool with CRDs is two Applications: the chart (wave 0, `ServerSideApply=true` for big CRDs) and its config (wave 1, `SkipDryRunOnMissingResource=true` and a `retry`).
- A wave on an ApplicationSet orders only the ApplicationSet itself, not the Applications it makes.

## AppProjects

- Every Application has a project with only its repos, namespaces and cluster-scoped kinds. `default` allows nothing.
- Workload projects get `Namespace` as their only cluster-scoped kind.
- People log in through SSO with `role:readonly`; only the admin team can sync or delete. The built-in admin is off.

## Promotion and rollback

- **The same digest goes from dev to prod.** Never rebuild for prod, never deploy a tag.
- **A person approves prod**, by merging. Require an approval on that PR if it's a team.
- **Full e2e on dev:** a Job with `argocd.argoproj.io/hook: PostSync` in `overlays/dev` (not `base/`), with `hook-delete-policy: BeforeHookCreation`. It runs once dev is healthy; if it fails, the sync fails. By itself it doesn't stop prod.
- **Optional gate, folders only:** the prod PR doesn't exist until dev passed. Argo CD Notifications in dev calls GitHub's `repository_dispatch` when the sync succeeded and the app is healthy (`oncePer` the synced revision), and a `promote` workflow opens the prod PR from the digest in `overlays/dev` **at that revision**, not at the tip of `main`. Then remove the prod PR from CI's `deliver`. It needs a GitHub token in dev that can write to the repo, so ask first. Treat the payload as untrusted: accept only a 40-character hex SHA that is on `main`.
- **Roll back with `git revert`** of the deploy commit. With auto-sync on, Argo CD's own rollback is refused, and a manual `kubectl rollout undo` is healed away. On branches, revert the revert before the next release, or promoting conflicts on the digest line.
- A revert brings back the image, not the database. Check for migrations before you suggest it.
- Kyverno refuses a revert to an image that no longer verifies, so keep the signatures in the registry as long as the images.

## Signature check at admission

`references/verify-images.yaml`: in the app's namespace, every container, init and ephemeral container must be signed, and have an SBOM attested, by exactly our workflow on `main`.

- Use `ImageValidatingPolicy` (`policies.kyverno.io/v1`). `ClusterPolicy` with `verifyImages` is deprecated since Kyverno 1.20.
- `matchImageReferences: "*"`, so an image from any other registry is refused instead of skipped.
- The `subject` is the full workflow URL with `@refs/heads/main`, not a regex. `.*` accepts any workflow of any repo.
- A private registry needs credentials for Kyverno too: the cloud's workload identity (Terraform, on the one repository), or a pull secret in its namespace.
- `validationActions: [Deny]` from the start on a new namespace. If unsigned images already run there, start with `[Audit]`, and tell the user that `Audit` blocks nothing.
- Give the reports controller `get, list, watch` on `pods/ephemeralcontainers` (`reportsController.rbac.clusterRole.extraResources`). Without it the policy never turns ready, and Argo CD shows it as Degraded.
- Run three admission replicas with a PodDisruptionBudget in prod. The webhook fails closed, so one restarting pod would block every pod create.
- **Not confirmed yet:** Kyverno accepting the keyless CycloneDX SBOM that our CI attests. A keyless signature and GitHub's own SBOM attestation passed; a key-signed CycloneDX one was refused. Check it on dev before you rely on it in prod.
- Use it on the app namespaces only. Nobody signs the platform charts' images for us.

## When a sync is stuck

Read-only first: `kubectl -n argocd get applications`, then `describe` the one that isn't `Synced` and `Healthy`. Fix it in Git, not on the cluster.

- **Root stops at a wave:** a child in that wave isn't healthy. Find the object in it that isn't.
- **"could not find" a kind:** config synced before its CRD. Wrong or missing wave.
- **Always OutOfSync:** something else writes that field (an HPA writing `replicas`, a webhook, a chart that generates a certificate on every render). Remove it from Git or turn it off in the chart; `ignoreDifferences` last.
- **New pods refused:** read the Kyverno message. Usually an unsigned image, or Kyverno can't read the registry.

## Safety

Never `argocd app sync`, `delete` or `rollback`, and never `kubectl apply`, `edit` or `delete` on a shared cluster unless the user asked. A merge to the branch Argo CD follows **is** a deploy: say so before you push or merge one.

## Verify

```bash
kustomize build gitops/workloads/<app>/overlays/<env>     # every overlay
helm template gitops/apps -f gitops/apps/values-<env>.yaml
```
Report what changes on each cluster, from the diff of the rendered output.

## Review checklist

When reviewing GitOps code, flag:
- a change that reaches prod without a person approving it, or a dev deploy that also changes prod
- an image by tag, or a digest in `base/`
- prod child apps following `main` in a branch setup
- a signature check before Kyverno can read the registry; `Audit` described as protection; a subject that isn't one workflow on `main`; an image pattern that lets other registries through
- `retry` without `refresh: true`
- secrets in Git, sealed or not, when the project has a secret store
- Applications in the `default` project, or projects with `*` repos, destinations or cluster kinds
- waves without the Application health check; CRDs and their config in one wave
- a finalizer on root; `prune` or `selfHeal` off without a reason
- e2e hooks in `base/`, where they run on prod
