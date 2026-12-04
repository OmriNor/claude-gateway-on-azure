# Claude apps gateway on Azure: guide for agents

This repository deploys a self-hosted Claude apps gateway (`claude gateway`) on Azure Container Apps. Developers sign in through Microsoft Entra ID, a policy per Entra group controls Claude Code and Claude Desktop, spend caps limit cost, and Microsoft Foundry is the upstream. The deployment is private: clients reach one hostname on an Application Gateway with a private IP. Everything is built with `az` CLI commands that the setup README lists in order.

## Where to look

- **Deploying, or any Azure command:** read `docs/setup/README.md` first. It is the single source of truth: architecture, prerequisites, 14 numbered steps, the optional second region (Phase 2, steps B1 to B9) and the database failover runbook. Read the prerequisites and the step you are about to run before you run it.
- **The picture:** `docs/architecture/production.png`, editable as `production.drawio`.
- **What each file is:** the table in `README.md`. The files you edit are `docs/setup/env.sh` (values), `docs/setup/env.local.sh` (secrets) and `gateway/gateway.yaml.tmpl` (gateway policy and settings).

## How to deploy

1. **Collect the inputs from the human first.** You cannot invent them: subscription and region; the hub VNET and its resource group (peering target) and the address ranges to use; the Foundry resource, its resource group and its Claude deployment names; the object IDs of the Entra groups (devs, restricted, admins); the gateway hostname; the TLS certificate; who owns DNS; the existing alert action group; how clients receive configuration (MDM).
2. **Create the two env files.** Copy `docs/setup/env.sh.example` to `docs/setup/env.sh` and `docs/setup/env.local.sh.example` to `docs/setup/env.local.sh`. Fill in every value that is not marked optional. An empty variable breaks a later command in a confusing way.
3. **Source `docs/setup/env.sh` from the repository root in every new shell.** Later steps export more variables (`UAMI_ID`, `KV_URI`, `PG_HOST` and others); a new shell must repeat the lookups the step lists.
4. **Run the README in order:** prerequisites, then steps 1 to 14. Run Phase 2 only when the human asks for a second region.
5. **Check each step before the next.** Every step ends with check commands and the expected output. The step is done when the output matches. Fix a mismatch before you continue.
6. **Change the gateway configuration this way:** edit `gateway/gateway.yaml.tmpl`, render it with `scripts/render.sh`, update the `gateway-yaml-b64` secret with `az containerapp secret set`, then restart with `az containerapp revision restart` (step 10, "To change the config later"). Confirm `claude gateway listening` in the boot log.

## Stop and ask the human

Do these only with the human, because they need a person, a role you lack, or a decision:
- **Admin consent** for the Entra app (needs a directory admin role; step 9).
- **The TLS certificate:** import it into the Key Vault yourself only if the human gave you the file and its password (step 5).
- **The DNS record** for the gateway hostname, and trust in a private CA on client machines (step 6 and step 13).
- **Claude model deployments in Foundry:** an Anthropic deployment needs organization details that the CLI cannot send, so the human creates them in the Foundry portal.
- **Entra group membership,** the alert action group and its receivers, and the delivery of client settings by MDM (step 13).
- **Any deletion:** deleting a resource group, Key Vault, database or Entra object cannot be undone. Show the exact commands and wait for approval.

## Rules

- **`az` CLI only.** No Bicep, no `az rest`.
- **Values live in `docs/setup/env.sh`.** Every environment-specific value is a variable there. Secrets live only in `docs/setup/env.local.sh` (gitignored); step 4 copies them into Key Vault. Never print a secret, put one in a document, or commit one.
- **Edit `*.tmpl` files, never the rendered files** (`gateway/gateway.yaml`, `client/managed-settings.json`, `client/desktop-config.json`, `gateway/app.yaml`). `scripts/render.sh` fails on any unset `@@VAR@@`, comments included, so set every variable the template names.
- **Keep the documents generic.** No real addresses, regions, names or IDs in any file except `docs/setup/env.sh`.
- **Trust the README's markers.** A command is either run once or marked "not run" or "unverified". Treat a marked command as untested: run it where you can undo it, check the result, then correct the README.
- **Keep the README true.** If a command or an expected output differs from what you see, fix the README in the same change. The README assumes a fresh install and has no "reuse an existing resource" paths.
- **Keep the `security` workflow green** (`.github/workflows/security.yml`: gitleaks over the history, trivy, shellcheck, hadolint, actionlint). Before you push, run `shellcheck -x scripts/*.sh gateway/entrypoint.sh` on shell you changed. A leaked secret stays in git history after you delete it: rotate it, do not just remove the line.
- **Never add a Copilot co-author trailer to a commit.**

## Pitfalls that cost time

- **A stopped database or gateway looks like an app failure.** A policy or schedule can stop Postgres or the Application Gateway. Check `az postgres flexible-server show` (state `Ready`) and `az network application-gateway show` (`Running`) before you debug the app. Replicas `NotRunning` with `could not connect to Postgres at boot` means the database.
- **`az containerapp update --yaml` replaces the whole container definition.** Export the app first, as in step 10, or the environment variables are lost. The exported YAML lists secret names, not values; keep it out of git.
- **Role assignments take minutes.** A `Forbidden` on a Key Vault or ACR command right after granting a role usually passes on a retry.
- **The Entra client secret is shown once.** Step 9 writes it to `env.local.sh` and the vault in one flow; do not lose it between the two.
- **Claude Code pins the gateway certificate's fingerprint.** A renewed certificate asks every developer to trust it again; treat renewal as a planned event.
- **Never redirect `/oauth/*`** at any layer: Claude Code does not follow redirects.
- **A request lands on one replica.** When you read live logs, check each replica (`az containerapp replica list`).
- **The `claude` binary version matters.** `CLAUDE_VERSION` in `env.sh` pins the image. The README states the minimum versions for the readiness grace period, managed MCP servers and Desktop; build a new image when you need a newer feature.

