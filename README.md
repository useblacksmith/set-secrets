<p align="center">
  <picture>
    <!-- Dark mode -->
    <source media="(prefers-color-scheme: dark)" srcset="./wordmark-white.svg" width="300">
    <!-- Light mode -->
    <source media="(prefers-color-scheme: light)" srcset="./wordmark-black.svg" width="300">
    <img alt="Blacksmith Logo" src="./wordmark-black.svg" width="300">
  </picture>
</p>

> [!WARNING]
> **Alpha.** This action and its API may change without notice. Contact Blacksmith support to enable it for your organization.

A GitHub Action that sets Blacksmith secrets from a CI job. Hand Blacksmith short-lived credentials your CI already mints, such as an AWS CodeArtifact token from an OIDC role, instead of storing a long-lived key in Blacksmith settings. [code]smith and Proof sessions get these secrets as env vars.

# How it works

The action runs on a Blacksmith runner and authenticates with the token Blacksmith gives every job. No extra authentication secret or permission is needed. In the default `legacy` mode, each value becomes a **Team** secret that is:

- **Org-wide.** [code]smith and Proof sessions in every repository see it. Give a value meant for one repository its own name, such as `API_CODEARTIFACT_TOKEN`.
- **Sensitive.** It is write-only: nobody can read it back in the dashboard or API.
- **Created or replaced on each run, with no expiry.** Refresh it more often than the credential expires.
- **Managed by CI.** Blacksmith settings link it to the workflow that set it and block edits, since the next run would overwrite them. You can still delete it. [code]smith sessions see the workflow too, so they can rerun it when a value expires.

Each call is all-or-nothing: if any secret is refused, none changes. New [code]smith turns and Proof runs pick up the latest values when they start.

# Usage

```yaml
- id: mint
  run: |
    token=$(mint-my-token)
    echo "::add-mask::${token//%/%25}"
    echo "token=$token" >> "$GITHUB_OUTPUT"
- uses: useblacksmith/set-secrets@v0.1
  with:
    secrets: |
      MY_TOKEN=${{ steps.mint.outputs.token }}
      MY_API_KEY=${{ secrets.MY_API_KEY }}
```

Each line is `NAME=value`, split at the first `=`, with whitespace trimmed and blank lines ignored. Values must be single-line.

Mask a value in the step that produces it, as above: GitHub logs action inputs before the action runs, so its own masking is too late. `secrets.*` values are already masked.

| Name                         | Description                                                                                   |
| ---------------------------- | --------------------------------------------------------------------------------------------- |
| `secrets` (input, required)  | 1 to 10 `NAME=value` lines. Names use letters, digits and underscores. Values up to 8KB each. |
| `created` (output)           | JSON array of the secret names this run created                                               |
| `updated` (output)           | JSON array of the secret names whose value this run replaced                                  |

Read outputs with `fromJSON`, e.g. `contains(fromJSON(steps.set.outputs.created), 'MY_TOKEN')`.

# Example: AWS CodeArtifact

CodeArtifact tokens last up to 12 hours. This workflow mints one every 6 hours with your CI's OIDC role and hands it to Blacksmith.

```yaml
# .github/workflows/refresh-codeartifact-token.yml
name: Refresh CodeArtifact token

on:
  schedule:
    - cron: "0 */6 * * *"
  workflow_dispatch:
  pull_request:
    paths:
      - .github/workflows/refresh-codeartifact-token.yml

permissions:
  id-token: write

jobs:
  refresh:
    runs-on: blacksmith-2vcpu-ubuntu-2404
    steps:
      - uses: aws-actions/configure-aws-credentials@v4
        with:
          role-to-assume: arn:aws:iam::<account-id>:role/<ci-role>
          aws-region: <region>
      - id: mint
        run: |
          token=$(aws codeartifact get-authorization-token --domain <domain> \
            --domain-owner <account-id> --query authorizationToken --output text)
          echo "::add-mask::$token"
          echo "token=$token" >> "$GITHUB_OUTPUT"
      - uses: useblacksmith/set-secrets@v0.1
        if: github.event_name != 'pull_request'
        with:
          secrets: CODEARTIFACT_AUTH_TOKEN=${{ steps.mint.outputs.token }}
```

Pull requests that edit the workflow run it to check that minting works, then skip setting the secret, since the action refuses pull request events. After merging, run it once with **Run workflow** so the token exists before the first scheduled run. Your role's trust policy must allow the default branch, which scheduled runs use. Pull request runs also need it to allow `repo:<owner>/<repo>:pull_request`, but that lets any same-repository pull request run its own code with the role and obtain a CodeArtifact token before review. Only add it if everyone who can open such pull requests may hold that token, or point pull requests at a separate role with read-only access. Otherwise, drop the `pull_request` trigger.

# Proof secret sync

`proof-secrets-v1` is for Blacksmith-generated workflows tied to an approved sync intent. It syncs repository-scoped Team secrets for Proof, not org-wide secrets. Use the full action commit SHA approved by Blacksmith, not a floating tag. The backend must verify the workflow and runner before accepting a receipt.

```yaml
- uses: useblacksmith/set-secrets@<approved-commit-sha>
  with:
    mode: proof-secrets-v1
    intent-id: '<blacksmith-issued-intent-uuid>'
    names: DEPLOY_TOKEN,STAGING_API_KEY
  env:
    PROOF_SYNC_SECRET_DEPLOY_TOKEN: ${{ secrets.DEPLOY_TOKEN }}
    PROOF_SYNC_SECRET_STAGING_API_KEY: ${{ secrets.STAGING_API_KEY }}
```

Use the exact approved names (1 to 10), and pass values only through the prefixed environment variables, not the `secrets` input. The action preserves nonblank values as supplied, including leading and trailing whitespace and line breaks. The backend accepts multiline values up to 8,192 bytes each. An absent or blank value is reported as missing, and the action still sends a receipt if all names are missing.

On success, the step summary and log list `not_found` names (absent or blank) and `unusable` names (submitted values the backend skipped, for example because they exceed 8,192 bytes). The backend can still save the other values. A missing or malformed `unusable` list is treated as empty. The `not_found` step output remains a JSON array of missing names. The legacy `created` and `updated` outputs are not set in this mode.

The action retries HTTP 503 with bounded backoff. It fails on other errors without showing the response body or falling back to the org-wide writer.

# Legacy security

- Only jobs triggered by your repository's own code, such as `push`, `schedule` and `workflow_dispatch`, can set secrets.
- Jobs triggered by a pull request, its reviews or review comments can't, even when the branch is in the same repository, since that code may come from a fork or be unreviewed. The step fails, so a workflow that also runs on pull requests should skip it with `if: ${{ !startsWith(github.event_name, 'pull_request') }}`.
- Dependabot jobs can't either. GitHub withholds secrets from them.
- Any allowed job in any of your organization's repositories can replace these secrets. Review who can push to default branches and run workflows.
- The action can't touch personal secrets or repository-scoped Team secrets.
- Values are encrypted at rest and masked in the job log. Errors name the line number, never the line.

# License

MIT. See [LICENSE](LICENSE).
