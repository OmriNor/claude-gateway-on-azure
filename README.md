# Claude gateway on Azure

A self-hosted [Claude apps gateway](https://code.claude.com/docs/en/claude-apps-gateway) on Azure Container Apps, for governing how developers use Claude Code (and Claude Desktop). It signs users in through Microsoft Entra ID, applies a policy per identity-provider group, enforces spend caps, and uses Microsoft Foundry as the model provider.

The design is a private, zone-redundant deployment: clients reach one hostname on an Application Gateway with a private IP, which forwards to a Container Apps app (several replicas) backed by a zone-redundant PostgreSQL Flexible Server. A second region (a second Container Apps environment and a cross-region read replica of the database) is planned as an optional second phase.

![Production architecture](docs/architecture/production.png)

## Start here
| You want to | Read |
| --- | --- |
| Build it | [`docs/setup/README.md`](docs/setup/README.md): the design, the prerequisites, the 14 numbered steps (registry, database, identity, Key Vault and secrets, Application Gateway and certificate, DNS, image, environment, Entra app, container app, verification, caps, clients, policy checks), and the planned second region |

## Layout
| Path | What it is |
| --- | --- |
| `docs/setup/README.md` | The setup guide, `az` CLI only (no Bicep, no `az rest`). |
| `docs/setup/env.sh.example` | Every environment-specific value as a variable. Copy it to `env.sh` (gitignored) and fill it in. |
| `docs/setup/env.local.sh.example` | The secrets. Copy it to `env.local.sh` (gitignored); `env.sh` sources it last. |
| `docs/architecture/` | The architecture diagram: `production.drawio` (editable) and `production.png` (embeds the XML, so it opens in draw.io too). |
| `gateway/` | The container image (`Dockerfile`, `entrypoint.sh`), the gateway config template `gateway.yaml.tmpl` and the container health probes `probes.yaml`. |
| `client/` | The client templates: the managed settings that point Claude Code at the gateway, and the Claude Desktop configuration file (`desktop-config.json.tmpl`) for a machine without MDM. |
| `.github/` | The `security` workflow (secret scan of the whole history with gitleaks, trivy for vulnerabilities and misconfiguration, shellcheck, hadolint and actionlint) and Dependabot for the workflow actions and the image base. It runs on every pull request, on pushes to `main` and weekly. |
| `scripts/` | `render.sh` (fills a `*.tmpl` from the environment) and `set-spend-limits.sh` (an example of setting spend caps through the admin API; write your own script or pipeline for real use). |

Files rendered from templates (`gateway/gateway.yaml`, `client/managed-settings.json`) and everything holding secrets are gitignored. Edit the templates, never the rendered files.

## How to use it
1. Copy `docs/setup/env.sh.example` to `docs/setup/env.sh` and `env.local.sh.example` to `env.local.sh`, and fill them in.
2. From the repository root, run `source docs/setup/env.sh`.
3. Follow [`docs/setup/README.md`](docs/setup/README.md) in order: prerequisites (tools, permissions, region, providers, Foundry), then steps 1 to 14.
