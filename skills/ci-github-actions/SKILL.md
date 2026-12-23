---
name: ci-github-actions
description: The user's rules for app CI with GitHub Actions - job order (secrets, test, build, e2e, push, sign, deliver), building the image once, actions pinned to a commit SHA, read-only permissions, keyless cloud login, Trivy and Gitleaks, smoke tests on a throwaway kind cluster, Cosign keyless signing with an SBOM, and delivering by digest through Git so CI never touches a cluster. Use this whenever writing, reviewing or debugging a GitHub Actions workflow that tests, builds, scans, signs, pushes or deploys an app or container image, or when deciding where slow tests run or how a release reaches dev and prod. For what happens in the cluster after that (Argo CD, promotion, rollback) use gitops-argocd; for workflows that run Terraform use terraform-guidelines.
---

# CI with GitHub Actions

CI proves a change is good and writes the result to Git. The cluster pulls it from there (`gitops-argocd`). So CI has no cluster credentials, and the image that ships is the one that was tested.

**Not yet run on GitHub.** The `deliver` steps were tested against a local Git remote. Say so when you rely on the `e2e` and `deliver` jobs.

Examples:
- `~/.claude/skills/terraform-{gcp,aws,azure}/references/rendered/.github/workflows/app.yaml`: `secrets` to `sign`, per cloud. They are the reference: copy them into the app's repo and adapt them there.
- `references/e2e-and-deliver.yaml`: the two jobs those files leave as a TODO.

## The jobs

```
pull request:   secrets + test -> build -> e2e
push to main:   secrets + test -> build -> e2e -> push -> sign -> deliver
```

| Job | What it does | Permissions beyond `contents: read` |
|---|---|---|
| `secrets` | Gitleaks over the whole history (`fetch-depth: 0`), from its image pinned by digest: the action needs a licence for organisations | none |
| `test` | lint, unit tests, and `kustomize build` of every overlay | none |
| `build` | `docker build` once, Trivy on the image and the Dockerfile, save as a 1-day artifact | none |
| `e2e` | kind on the runner, deploy the artifact, call the health endpoint | none |
| `push` | load the artifact, tag with the commit SHA, push, output the digest | `id-token: write` |
| `sign` | SBOM, `cosign sign` and `cosign attest`, all by digest | `id-token: write` |
| `deliver` | write the digest to Git | none, it uses a GitHub App token |

- **Build once.** `e2e` tests the artifact and `push` retags those same bytes. A `docker build` in `push` ships something nobody tested.
- **Scan before the push**, so a bad image never reaches the registry. Fail on fixable `CRITICAL,HIGH` only (`ignore-unfixed: true`): a check that fails on things nobody can fix gets switched off.
- **`push`, `sign` and `deliver` run only on a push to `main`.** The `if:` saves a run; the cloud's trust policy is what enforces it.
- **PRs get the quick smoke test only.** Slow tests run on dev after the deploy (see `gitops-argocd`). Put them between `e2e` and `push` only if a bad image must never ship and every release can wait.

## Workflow rules

- **Pin every action to a full commit SHA** with the version in a comment: `uses: actions/checkout@<sha> # v7.0.1`. A tag can be moved to other code. Look the SHA up (`gh api repos/OWNER/REPO/commits/TAG --jq .sha`), never write one from memory.
- `permissions: contents: read` at the top; a job that needs more asks for it itself.
- `persist-credentials: false` on checkout, except in the job that pushes to Git.
- `concurrency` per workflow and ref. Cancel older runs on PRs only: `cancel-in-progress: ${{ github.event_name == 'pull_request' }}`. On `main` runs queue, so a deliver is never cut off halfway.
- Pin the runner (`ubuntu-24.04`) and set `timeout-minutes` on every job.
- Never put `${{ github.event.* }}` text (titles, branch names, commit messages) inside `run:`. Pass it through `env:`, or it runs as code.
- Don't use `pull_request_target` to build or test PR code: it runs with the repo's secrets.

## Keyless login

- `id-token: write` on the job, then the cloud's login action. No keys in GitHub secrets.
- The trust pins repo, branch **and workflow file**. Renaming the workflow or moving the job to another file breaks the login, and so does changing only one side: edit the workflow and `ci/main.tf` together, with the cloud's `terraform-*` skill loaded.
- The cloud identity can push to the one registry or repository, and nothing else.

## Sign by digest

- `cosign sign --yes "$IMAGE@$DIGEST"`, never a tag: a tag can move after signing.
- The signer's identity is `https://github.com/OWNER/REPO/.github/workflows/FILE@refs/heads/main`. Kyverno matches that exact string, so renaming the workflow breaks admission too.
- Keyless signatures go to the public Rekor log, with the repo and workflow name in them. Ask first if the repo is private.

## Deliver

Default is a **folder per environment** on `main`: `deliver` commits the digest to `overlays/dev` and opens a PR that does the same in `overlays/prod`. Merging that PR is the release. Use a **branch per environment** (`env/dev`, `env/prod`) if the project already does, or if every config change has to pass through dev first: then CI opens one PR into `env/dev`, and people promote `env/dev` into `env/prod` with a merge commit, never a squash.

- **A deploy commit must not start a build.** Filter `paths` on the `push` trigger to the app and the workflows. Otherwise merging the prod PR builds a new image and opens the next prod PR, forever.
- **No paths filter on `pull_request` when checks are required:** a check that never starts blocks the merge. Let `test` detect a PR that only changes an overlay's `kustomization.yaml`, and skip `build` and `e2e` with an `if:` (a skipped job counts as passed). Rollbacks are quick that way.
- One fixed branch per app (`deploy/<app>-prod`), so a newer build updates the open PR instead of adding another.
- **Write with a GitHub App token**, the App being the only one that may bypass the rule on `main`. `GITHUB_TOKEN` can't push to a protected `main`, and a PR it opens starts no checks. Keep the App's key in a GitHub environment that only `main` can use, not in the repo's secrets, where any PR workflow in the repo can read it.
- The ruleset on `main` needs an approval that a new push dismisses, or someone approves one version and ships the next.
- A PR that says which commit, which digest and which checks passed is one a person can approve.

## Verify

```bash
actionlint .github/workflows/*.yaml
kustomize build <every overlay>
```
Then read the first real run. `deliver` can only be checked on GitHub, so say it's unproven until it ran.

## Review checklist

When reviewing a workflow, flag:
- a PR, fork or other workflow that can reach the cloud login, the registry or a write token
- long-lived cloud keys in GitHub secrets; cluster credentials or `kubectl` against a real cluster in CI
- an image rebuilt after it was tested; a deploy or signature by tag instead of digest
- actions on a tag or branch; `permissions` missing at the top, or wider than the job needs
- event text inside `run:`; `pull_request_target` with a checkout of PR code
- a merged deploy PR that starts the app pipeline again
- a push or sign that doesn't depend on every check before it
- the deploy App's key in repo secrets; a required check behind a paths filter
- scans that can't fail the run (`exit-code` missing, `continue-on-error`)
- no `concurrency`, no `timeout-minutes`
