# claude-platform-engineer

[![Terraform](https://img.shields.io/badge/Terraform-1.6%2B-844FBA?logo=terraform&logoColor=white)](https://developer.hashicorp.com/terraform)
[![Claude Code](https://img.shields.io/badge/Claude_Code-subagent_%2B_skills-D97757?logo=claude&logoColor=white)](https://claude.com/claude-code)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

This repo holds a Claude Code subagent called `platform-engineer`, along with the skills it uses. They cover my cloud-agnostic Terraform guidelines, playbooks for GKE, EKS and AKS, CI with GitHub Actions and GitOps with Argo CD. More Kubernetes add-on and security skills (Velero, the rest of Kyverno) come later.

```
agents/platform-engineer.md   the subagent; preloads terraform-guidelines, loads the other skills on demand
skills/terraform-guidelines/  layout, state, naming, depends_on, protection, identity, CI, failed applies, verify
skills/terraform-gcp/         private GKE, KMS root, Workload Identity (Federation), Cloud SQL, floci
skills/terraform-aws/         EKS, Pod Identity, KMS, RDS, keyless CI   (not yet proven on a real account)
skills/terraform-azure/       AKS, workload identity, Flexible Server, keyless CI   (not yet proven)
skills/ci-github-actions/     app pipeline: test, build once, scan, sign, deliver by digest   (not yet run on GitHub)
skills/gitops-argocd/         Argo CD layout, dev to prod promotion, rollback, signature checks   (tested on kind, not on a cloud cluster)
```

Each cloud skill has a `SKILL.md` and, in `references/rendered/`, a complete example: a dev and a prod env for a made-up company, `acme`. Both have managed Postgres and HTTPS, prod is HA, and GitHub Actions pushes images from `acme/app`. Copy from it and change the names. `references/options/` holds the files to add for Postgres or MySQL inside the cluster (CloudNativePG, MOCO), a Shared VPC (AWS and GCP) and budgets on GCP. Every example passes `terraform fmt` and `terraform validate`.

## Install

### Option 1: symlink (recommended)

With symlinks, any edit you make in `~/.claude` lands in this repo, ready to commit.

```bash
git clone git@github.com:semirm-dev/claude-platform-engineer.git ~/workspace/claude-platform-engineer
cd ~/workspace/claude-platform-engineer
mkdir -p ~/.claude/agents ~/.claude/skills
ln -s "$PWD/agents/platform-engineer.md" ~/.claude/agents/
for s in skills/*; do ln -s "$PWD/$s" ~/.claude/skills/; done
```

### Option 2: copy

```bash
git clone git@github.com:semirm-dev/claude-platform-engineer.git
cd claude-platform-engineer
mkdir -p ~/.claude/agents ~/.claude/skills
cp agents/platform-engineer.md ~/.claude/agents/
cp -R skills/* ~/.claude/skills/
```

## Update

### If you used symlinks

```bash
cd ~/workspace/claude-platform-engineer
git pull
ln -sfn "$PWD/agents/platform-engineer.md" ~/.claude/agents/
for s in skills/*; do ln -sfn "$PWD/$s" ~/.claude/skills/; done
```

Changes to existing skills arrive with `git pull`. The `ln` lines are for new skills, which have no link yet. They're safe to run every time.

If a skill was renamed or removed, its old link stays behind and points to nothing. This lists such links, so you can `rm` them:

```bash
find -L ~/.claude/agents ~/.claude/skills -maxdepth 1 -type l
```

### If you copied the files

Run `git pull` in your clone, then the two `cp` lines from the install step again. Files that were removed from this repo stay in `~/.claude` until you delete them.

Either way, start a new Claude Code session afterwards.

## Check it works

Start a new Claude Code session, then:

- run `/agents` and check that `platform-engineer` is listed
- check that the `terraform-*`, `ci-github-actions` and `gitops-argocd` skills appear in the session's skill list

## Notes

- The agent runs `terraform fmt` and `terraform validate`, and checks for missing `depends_on` on IAM grants and APIs by reading the code. It doesn't run `apply`, `destroy` or state commands unless you ask it to.
- The CI and GitOps skills haven't run end to end on a real cluster yet.
- The AWS and Azure skills haven't been applied to a real account yet. They carry a warning, and the Azure one lists open questions where there's more than one good answer. Remove the warning once a real project proves them.

## License

[MIT](LICENSE)
