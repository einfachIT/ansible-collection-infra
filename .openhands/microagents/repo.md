# OpenHands Workflow Rules — ansible-collection-infra

## Single-Repo Scope

Work strictly on **one** GitHub Issue in `einfachIT/ansible-collection-infra` (einfachIT.hpc) at a time.
Never modify, commit, branch, or push code to:

- `einfachIT/epic-server-config` (einfachIT.epic)
- `einfachIT/ansible-collection-epic` (einfachIT.epic)
- any other repository

## Read-Only Reference

If you need to inspect inventory, host/group vars, playbooks, or downstream usage in
`einfachIT/epic-server-config` or `einfachIT/ansible-collection-epic`:

- Clone them read-only into `/tmp/ref-repos/` (never inside `/workspace`)
- Or inspect via `gh api`

## Cross-Repo Dependency Rule

If resolving an issue here requires changes in `einfachIT/epic-server-config` or
`einfachIT/ansible-collection-epic`:

1. **Do NOT** modify their code.
2. Run `gh issue create --repo einfachIT/<TARGET-REPO> --title "..." --body "..."`
   using `$GITHUB_TOKEN` with full technical details.
3. Link the new issue URL in your Pull Request here.

## Ansible & Molecule Guardrails

- **Never** touch `secrets_*.yml` without `ansible-vault`.
- Always run these before opening a Pull Request:
  - `ansible-lint`
  - `ansible-test sanity` (if applicable)
  - Molecule (`verify.yml`) via `DOCKER_HOST`
