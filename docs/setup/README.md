# Claude apps gateway on Azure Container Apps: setup (az CLI only)

This guide uses native `az` commands. Every environment-specific value is a variable in [`env.sh`](env.sh).
Fill it in once, then run the sections in order from the repo root. The secrets `PG_PASSWORD`, `GATEWAY_JWT_SECRET`, `GATEWAY_ADMIN_KEY` and `ENTRA_CLIENT_SECRET` live in a gitignored `env.local.sh` that `env.sh` sources last.  
Step 4 copies the application secrets into Key Vault, and the container apps read them from there.

Before step 1, fill in every value in `env.sh` that is not marked optional.
Source `env.sh` in every new shell, from the repository root:
```bash
source docs/setup/env.sh
```

The order of the work:
1. **Prerequisites**: what must exist or be decided before you build anything.
2. **Steps 1 to 14**: the stack in build order. Steps 1 to 6: registry, database, managed identity, Key Vault with the application secrets, Application Gateway with its certificate, name resolution for the clients. Steps 7 to 10: image, Container Apps environment, Entra app, container app. Steps 11 to 14: verify the gateway, set spend caps, configure the clients (Claude Code, Claude Desktop, and the Desktop admin console as an alternative), check policies.
3. **Availability and recovery**: what the design survives. What was not run on this stack is marked "not run" or "unverified" where it appears.
4. **Phase 2** (last) adds a second region to the same gateway: a second Container Apps environment and a cross-region read replica of the database. It was built and rehearsed end to end, including a planned database switchover and back. The forced promotion and the load figures were not run.

## Architecture

```
Claude Code client ──private network──> Application Gateway (private IP, TLS) ──> Container Apps (internal) ──> claude-gateway :8080
                                                                                                                     ├─ Postgres (private)
                                                                                                                     ├─ Entra ID (OIDC sign-in, group claims)
                                                                                                                     └─ Foundry (inference, via managed identity)
```

![Production architecture](../architecture/production.png)

The diagram is [`production.drawio`](../architecture/production.drawio).

| Left out | Instead | Add it when |
| --- | --- | --- |
| NAT Gateway | Azure default outbound access | An Upstream or firewall needs a fixed egress IP, or default outbound access stops working for the subnet. Attach it to the Container Apps subnet with no downtime. |
| Key Vault firewall or private endpoint | The public endpoint of the vault, protected by Entra and RBAC. The Application Gateway reads it through the Internet egress of its public IP | The customer forbids a public endpoint on the vault. Use a private endpoint in the gateway VNET (not one reached over global peering, where the traffic is dropped) with the `privatelink.vaultcore.azure.net` zone linked to that VNET, or a vault firewall that allows only the gateway subnet and the administrators. |
| WAF | Standard_v2 | The customer requires one. Then use WAF_v2 with body inspection off or in detection mode, tested for streaming. |
| Network security groups on the subnets | Azure's default rules, which let every VNET, peered and connected network reach every subnet | Recommended for production. |

## Prerequisites

### Tools on the machine running the commands
- Azure CLI with the `containerapp` extension
- `perl`, `curl`, `base64`
- `openssl`, to generate the secrets in `env.local.sh`
- Clients (the gateway serves both from one configuration):
  - Claude Code **>= 2.1.195** on every machine (>= 2.1.259 to push `managedMcpServers`)
  - Claude Desktop, with the gateway image built on Claude Code **>= 2.1.203** (needed for the Desktop bootstrap endpoint)

### Azure permissions
- Contributor on the subscription, plus permission to create role assignments (User Access Administrator or Owner)
- Entra ID: permission to create app registrations and to grant admin consent (a directory admin role). If you do not have it, ask an admin to run the consent command in step 9.

### Region
The region (`$LOCATION`) must offer the following for a zone-redundant deployment. The commands below check each item that a command can check.
- Three availability zones.
- Container Apps with workload profiles and zone-redundant environments in a virtual network. No command can query the zone-redundant part. The environment creation confirms it.
- Application Gateway v2 with availability zones.
- PostgreSQL Flexible Server, General Purpose tier, version 16 or later, with zone-redundant high availability (`az postgres flexible-server list-skus -l "$LOCATION"` lists it per size).
- To recover the database from the loss of a whole region, one of two paths. Without either, the database survives the loss of a zone and you can restore it to a point in time within the region, but not recover it if the region is lost.
  - **A cross-region read replica** (Phase 2, preferred): region B only has to offer PostgreSQL Flexible Server with the tier and size of the primary (General Purpose or Memory Optimized) and zone-redundant high availability, which protects the promoted server. Region A needs to offer nothing, and you can add the replica to a running server.
  - **Geo-redundant backup** with zone-redundant high availability and a paired region, because a geo-restore goes only to the pair. You choose it at create time (`zoneRedundantHaAndGeoBackupSupported` is `Enabled` in the same `list-skus` output). You cannot add it later.

Check the region (the expected output is in the comments):
```bash
source docs/setup/env.sh
LOCATION_NAME=$(az account list-locations --query "[?name=='$LOCATION'].displayName" -o tsv)
az account list-locations --query "[?name=='$LOCATION'].{name:displayName,zones:length(availabilityZoneMappings)}" -o table   # 3 zones
az provider show --namespace Microsoft.Network --query "resourceTypes[?resourceType=='applicationGateways'] | [0].zoneMappings[?location=='$LOCATION_NAME'].zones[] | join(',', @)" -o tsv   # 1,2,3
az provider show --namespace Microsoft.App --query "resourceTypes[?resourceType=='managedEnvironments'] | [0].locations" -o tsv | grep -cx "$LOCATION_NAME"   # 1
az containerapp env workload-profile list-supported -l "$LOCATION" --query '[0].name' -o tsv   # a profile name
az postgres flexible-server list-skus -l "$LOCATION" \
  --query "[0].supportedServerEditions[?name=='$PG_TIER'] | [0].supportedServerSkus[?name=='$PG_SKU'] | [0].supportedHaMode" -o tsv   # ZoneRedundant among the modes
az postgres flexible-server list-skus -l "$LOCATION" --query "[0].supportedServerVersions[?name=='16'] | length(@)" -o tsv   # 1
az postgres flexible-server list-skus -l "$LOCATION" --query "[0].[geoBackupSupported, zoneRedundantHaAndGeoBackupSupported]" -o tsv   # Enabled Enabled: only for the geo-redundant backup path
```
If a command shows that the region lacks something, pick another `$LOCATION` before you create anything. You cannot change it afterwards.

### Azure resource providers registered
```bash
az login
az account set --subscription "$SUBSCRIPTION_ID"
az extension add --name containerapp --upgrade --yes
for p in Microsoft.App Microsoft.ContainerRegistry Microsoft.DBforPostgreSQL Microsoft.KeyVault Microsoft.ManagedIdentity Microsoft.Network; do
  az provider register --namespace "$p" --wait
done
```
Registering an already registered provider changes nothing. To see the state of each provider:
```bash
for p in Microsoft.App Microsoft.ContainerRegistry Microsoft.DBforPostgreSQL Microsoft.KeyVault Microsoft.ManagedIdentity Microsoft.Network; do
  az provider show --namespace "$p" --query "{namespace:namespace,state:registrationState}" -o tsv
done   # each: Registered
```

### Upstream model provider
- A Microsoft Foundry resource (`$FOUNDRY_NAME`, in `$FOUNDRY_RG`) with the following Claude deployments. Set the variables in `env.sh` to the actual deployment names, which can differ from the client-facing model IDs.

  | Model | First choice | Failover |
  | --- | --- | --- |
  | Haiku 5.5 | Hosted on Azure (v2): `MODEL_HAIKU` | Hosted on Anthropic (v1): `MODEL_HAIKU_V1` |
  | Sonnet 5.5 | Hosted on Azure (v2): `MODEL_SONNET` | Hosted on Anthropic (v1): `MODEL_SONNET_V1` |
  | Opus 5.5 | Hosted on Azure (v2): `MODEL_OPUS` | Hosted on Anthropic (v1): `MODEL_OPUS_V1` |
  | Fable 5.2 | Hosted on Anthropic (v1): `MODEL_FABLE` | None; no Azure-hosted equivalent |

  Replace the mock v1 fallback names in `env.sh.example` when filling in `env.sh`. For each paired model, the two names must identify different deployments. Both upstreams use the same Foundry endpoint, so this does not protect against a shared endpoint outage. When failover uses v1, inference runs on Anthropic infrastructure outside Azure. See [Foundry hosting options](https://learn.microsoft.com/azure/foundry/foundry-models/concepts/claude-models-hosting-comparison) and [gateway failover behavior](https://code.claude.com/docs/en/claude-apps-gateway-config#multiple-upstreams).

  If upgrading an existing setup, update the deployment variables in `env.sh` for the versions above. Update any client settings that pin retired model IDs or use the old dotted Opus ID; the gateway now exposes `claude-opus-5-5`.

  If you do not use a model, remove its entry, its upstream allowlist entries, and its deployment variables. A missing deployment can return `DeploymentNotFound` at inference time even if the gateway starts.
- The gateway identity needs the `Foundry User` role (formerly `Azure AI User`) on the resource. Step 7 grants it to the user-assigned identity.

```bash
az resource list --name "$FOUNDRY_NAME" --query "[0].resourceGroup" -o tsv   # fills FOUNDRY_RG
az cognitiveservices account list-models -g "$FOUNDRY_RG" -n "$FOUNDRY_NAME" --query "[?format=='Anthropic'].name" -o tsv   # empty: the resource's region offers no Claude
az cognitiveservices account deployment list -g "$FOUNDRY_RG" -n "$FOUNDRY_NAME" --query "[].{deployment:name,model:properties.model.name,version:properties.model.version}" -o table
```

Check that each `MODEL_*` deployment name appears with the expected model and hosting version from the table.

### Identity provider
- Microsoft Entra ID tenant that issues OIDC tokens.
- Security groups in the customer's tenant that match the policies in `gateway/gateway.yaml.tmpl`, with the users assigned. The template ships three sample policies (devs, restricted and admins). Adapt its `match` entries and `allowed_groups` to the customer's groups, and put each group's object ID in `env.sh` (`GROUP_DEVS_ID`, `GROUP_RESTRICTED_ID`, `GROUP_ADMINS_ID`). This guide neither creates nor populates the groups.

*Why:* the gateway matches policies, spend caps and `oidc.allowed_groups` on group object IDs. A user in none of the listed groups cannot sign in. A user in several groups gets the first matching policy. Recreating a group changes its ID, and so the match. Step 9 makes Entra put the group IDs in the token.

### Resource group
A resource group for everything in this guide (`$RG`):
```bash
az group create --name "$RG" --location "$LOCATION"
```

### Monitoring workspace and notifications
The alerts are metric alerts that notify one existing action group, `$ALERT_GROUP_NAME` in `$ALERT_GROUP_RG`.  
The customer's operations team owns the action group, its receivers, their verification and any test mail. This guide only attaches rules to it.
```bash
az monitor log-analytics workspace create -g "$RG" -n "$LAW_NAME" -l "$LOCATION" --retention-time 90

AG_ID=$(az monitor action-group show -g "$ALERT_GROUP_RG" -n "$ALERT_GROUP_NAME" --query id -o tsv)
```
Define this helper once per shell. It creates the rules in `$RG` and uses `$AG_ID`. To change how long a condition must hold and how often it is checked, set `WINDOW` and `FREQ` in front of a call.
```bash
# metric_alert NAME RESOURCE_ID CONDITION SEVERITY DESCRIPTION   (condition: "avg cpu_percent > 90")
metric_alert() {
  az monitor metrics alert create -g "$RG" -n "$1" --scopes "$2" --condition "$3" --severity "$4" \
    --description "$5" --window-size "${WINDOW:-5m}" --evaluation-frequency "${FREQ:-1m}" \
    --action "$AG_ID" --auto-mitigate true -o none
}
```

Check what exists:
```bash
az monitor metrics alert list -g "$RG" --query "[].{name:name,sev:severity,enabled:enabled}" -o table
```

### Network
- A private network path from client machines to Azure. Claude Code **refuses a gateway whose hostname resolves to a public IP**.
  - An existing hub VNET (`$HUB_VNET_NAME`, in `$HUB_VNET_RG`).
- A virtual network with a subnet for the Application Gateway and a delegated one for Container Apps (Postgres gets its own, see below).
- That VNET peered with the hub VNET, so VPN clients can reach it.

Create a dedicated gateway vnet:
```bash
az network vnet create -g "$RG" -n "$VNET_NAME" -l "$LOCATION" \
  --address-prefixes "$VNET_CIDR" \
  --subnet-name "$SNET_ACA_NAME" --subnet-prefixes "$SNET_ACA_CIDR"
az network vnet subnet update -g "$RG" --vnet-name "$VNET_NAME" -n "$SNET_ACA_NAME" \
  --delegations Microsoft.App/environments --default-outbound-access true
az network vnet subnet create -g "$RG" --vnet-name "$VNET_NAME" -n "$SNET_AGW_NAME" \
  --address-prefixes "$SNET_AGW_CIDR"

SNET_ACA_ID=$(az network vnet subnet show -g "$RG" --vnet-name "$VNET_NAME" -n "$SNET_ACA_NAME" --query id -o tsv)
az network vnet subnet list -g "$RG" --vnet-name "$VNET_NAME" \
  --query "[].{name:name,cidr:addressPrefix,delegation:delegations[0].serviceName,defaultOutbound:defaultOutboundAccess}" -o table
```

Peer the VNET with the hub VNET. Create the hub side first, so gateway transit exists before the spoke uses it:
```bash
SPOKE_VNET_ID=$(az network vnet show -g "$RG" -n "$VNET_NAME" --query id -o tsv)
HUB_VNET_ID=$(az network vnet show -g "$HUB_VNET_RG" -n "$HUB_VNET_NAME" --query id -o tsv)

az network vnet peering create -g "$HUB_VNET_RG" -n "hub-to-${VNET_NAME}" --vnet-name "$HUB_VNET_NAME" \
  --remote-vnet "$SPOKE_VNET_ID" --allow-vnet-access --allow-forwarded-traffic --allow-gateway-transit
az network vnet peering create -g "$RG" -n "${VNET_NAME}-to-hub" --vnet-name "$VNET_NAME" \
  --remote-vnet "$HUB_VNET_ID" --allow-vnet-access --allow-forwarded-traffic --use-remote-gateways

az network vnet peering list -g "$RG" --vnet-name "$VNET_NAME" \
  --query "[].{name:name,state:peeringState,sync:peeringSyncLevel,remoteGateways:useRemoteGateways}" -o table
az network vnet peering list -g "$HUB_VNET_RG" --vnet-name "$HUB_VNET_NAME" \
  --query "[?name=='hub-to-${VNET_NAME}'].{name:name,state:peeringState,sync:peeringSyncLevel,gatewayTransit:allowGatewayTransit}" -o table
```

## Steps

### 1. Container registry
- An Azure Container Registry (`$ACR_NAME`) that the Container Apps environment can pull from, with admin user disabled.

Create it (Standard tier):
```bash
az acr create -g "$RG" -n "$ACR_NAME" -l "$LOCATION" --sku Standard --admin-enabled false
az acr show -g "$RG" -n "$ACR_NAME" --query "{sku:sku.name,adminUser:adminUserEnabled,state:provisioningState}" -o table
```

### 2. PostgreSQL
- A PostgreSQL server (version 16 or later) with a database (`$PG_DB`), reachable from the Container Apps subnet over a private path and requiring TLS (the gateway connects with `sslmode=require`).
- Zone-redundant high availability (a standby in another zone, automatic failover) on the General Purpose tier, 35 days of backup retention (the longest) and storage auto-grow.

Create a Flexible Server in its own delegated subnet:
```bash
az network vnet subnet create -g "$RG" --vnet-name "$VNET_NAME" -n "$SNET_PG_NAME" \
  --address-prefixes "$SNET_PG_CIDR" --delegations Microsoft.DBforPostgreSQL/flexibleServers
SNET_PG_ID=$(az network vnet subnet show -g "$RG" --vnet-name "$VNET_NAME" -n "$SNET_PG_NAME" --query id -o tsv)

az postgres flexible-server create -g "$RG" -n "$PG_NAME" -l "$LOCATION" \
  --admin-user "$PG_ADMIN_USER" --admin-password "$PG_PASSWORD" \
  --tier "$PG_TIER" --sku-name "$PG_SKU" --version 16 --storage-size 32 \
  --subnet "$SNET_PG_ID" --high-availability ZoneRedundant --backup-retention 35 --yes
az postgres flexible-server update -g "$RG" -n "$PG_NAME" --storage-auto-grow Enabled
az postgres flexible-server db create -g "$RG" -s "$PG_NAME" -d "$PG_DB"
```
Creating a zone-redundant server takes 10 to 15 minutes. If the CLI fails with a read timeout, run `az postgres flexible-server show` before you retry. The request may not have reached Azure, or the server may still be provisioning. Check the result:
```bash
az postgres flexible-server show -g "$RG" -n "$PG_NAME" \
  --query "{state:state,ha:highAvailability.mode,haState:highAvailability.state,zone:availabilityZone,standby:highAvailability.standbyAvailabilityZone,retention:backup.backupRetentionDays,autogrow:storage.autoGrow,geo:backup.geoRedundantBackup}" -o json
```

**Monitoring.** Every request needs the database, so it has the most alerts. Metrics are on by default. `max_connections` depends on the SKU, so the connection alert reads it from the server (each gateway replica opens up to 5):
```bash
PG_ID=$(az postgres flexible-server show -g "$RG" -n "$PG_NAME" --query id -o tsv)
PG_MAX_CONN=$(az postgres flexible-server parameter show -g "$RG" -s "$PG_NAME" -n max_connections --query value -o tsv)

metric_alert "${PG_NAME}-down"        "$PG_ID" "max is_db_alive < 1"                                  1 "Postgres does not answer: logins fail and /readyz goes red"
metric_alert "${PG_NAME}-cpu"         "$PG_ID" "avg cpu_percent > 90"                                 2 "Postgres CPU above 90% for 5 minutes"
metric_alert "${PG_NAME}-memory"      "$PG_ID" "avg memory_percent > 90"                              2 "Postgres memory above 90% for 5 minutes"
metric_alert "${PG_NAME}-storage"     "$PG_ID" "avg storage_percent > 90"                             2 "Postgres storage above 90%: a full disk stops writes"
metric_alert "${PG_NAME}-connections" "$PG_ID" "avg active_connections > $((PG_MAX_CONN * 80 / 100))" 2 "Postgres connections above 80% of max_connections: new replicas or logins will be refused"
metric_alert "${PG_NAME}-conn-failed" "$PG_ID" "total connections_failed > 5"                         3 "Failed connections to Postgres: bad credentials, a full connection limit or a network problem"
```

*Why these:*
- **`is_db_alive`, with `max`:** it is `1` while the server is up and `0` when not, once a minute. With `max` over five minutes, the rule fires only when every sample was `0`, so one missed sample does not page. The baseline checks every 15 minutes. This guide is tighter because a down database fails every login within seconds, and `store.readiness_grace_seconds` only covers a short outage. A zone failover (about two minutes with HA) stays under the window.
- **CPU, memory and storage at 90%** are the baseline thresholds. The baseline also alerts below 10 GiB of free storage. With auto-grow, the percentage is the better signal for this 32 GiB server, so that rule is left out.
- **Connections at 80% of the limit:** the baseline uses a fixed 120, which is above what a small SKU allows. Replicas times `store.max_connections` (default 5) stay far below the limit. A leak or a scale-out to many more replicas does not.
- **Left out:** the deadlock, IOPS and transaction-ID rules of the baseline. They guard performance, not uptime. On a Burstable server (not this design), also alert on `cpu_credits_remaining`, because an exhausted credit balance throttles it.

### 3. Managed identity
- One user-assigned managed identity (`$UAMI_NAME`) for the whole gateway. The container app uses it to pull its image and call Foundry (roles granted in step 7). The Application Gateway uses it to read its certificate from Key Vault, and the container app uses it to read its secrets from there (roles granted in step 4).

Create it now, because the Key Vault roles (step 4) and the Application Gateway (step 5) need it before step 7:
```bash
az identity create -g "$RG" -n "$UAMI_NAME" -l "$LOCATION"
UAMI_ID=$(az identity show -g "$RG" -n "$UAMI_NAME" --query id -o tsv)
UAMI_CLIENT_ID=$(az identity show -g "$RG" -n "$UAMI_NAME" --query clientId -o tsv)
UAMI_PRINCIPAL_ID=$(az identity show -g "$RG" -n "$UAMI_NAME" --query principalId -o tsv)
```

### 4. Key Vault and secrets
- One Azure Key Vault (`$KV_NAME`) holds the listener certificate (step 5) and every application secret. Each container app reads its secrets from the vault with the shared identity, so no app keeps its own copy.
- The vault has RBAC authorization and purge protection. The identity can read secrets. You can write secrets and certificates.

Create the vault and give out the roles:
```bash
az keyvault create -g "$RG" -n "$KV_NAME" -l "$LOCATION" \
  --enable-rbac-authorization true --enable-purge-protection true
KV_ID=$(az keyvault show -g "$RG" -n "$KV_NAME" --query id -o tsv)
KV_URI=$(az keyvault show -g "$RG" -n "$KV_NAME" --query properties.vaultUri -o tsv)   # https://<vault>.vault.azure.net/, with a trailing slash

ME_ID=$(az ad signed-in-user show --query id -o tsv)

az role assignment create --assignee-object-id "$UAMI_PRINCIPAL_ID" --assignee-principal-type ServicePrincipal \
  --role "Key Vault Secrets User" --scope "$KV_ID"
az role assignment create --assignee-object-id "$ME_ID" --assignee-principal-type User \
  --role "Key Vault Secrets Officer" --scope "$KV_ID"
az role assignment create --assignee-object-id "$ME_ID" --assignee-principal-type User \
  --role "Key Vault Certificates Officer" --scope "$KV_ID"
```
The role assignments can take a few minutes to take effect.  
The values come from `env.local.sh`. The Entra client secret does not exist yet: step 9 stores it.
```bash
az keyvault secret set --vault-name "$KV_NAME" -n pg-password         --value "$PG_PASSWORD"         -o none
az keyvault secret set --vault-name "$KV_NAME" -n session-jwt-secret  --value "$GATEWAY_JWT_SECRET"  -o none
az keyvault secret set --vault-name "$KV_NAME" -n admin-write-key     --value "$GATEWAY_ADMIN_KEY"   -o none
az keyvault secret list --vault-name "$KV_NAME" --query "[].name" -o tsv   # three names now, four after step 9
```

- **`GATEWAY_YAML_B64` stays a Container App secret:** it holds the configuration, and the template takes every secret value from the environment variables, so it holds no secret.

**Monitoring.** The vault is a dependency of every replica start and of the listener, so one rule watches it:
```bash
metric_alert "${KV_NAME}-availability" "$KV_ID" "avg Availability < 90" 1 "The Key Vault is not answering: replicas cannot start and the Application Gateway cannot read or renew the certificate"
```

### 5. Application Gateway and TLS certificate
The single entry point: clients reach `$GW_FQDN` on the private IP of the Application Gateway, which terminates TLS and forwards to the container app.

**Prerequisite: the certificate is in the vault.** Import the certificate for `$GW_FQDN` into the Key Vault from step 4 as `$KV_CERT_NAME` before you create the gateway.  
Then read the secret identifier and drop its version, so the Application Gateway always uses the latest version:
```bash
KV_SID=$(az keyvault certificate show --vault-name "$KV_NAME" -n "$KV_CERT_NAME" --query sid -o tsv)
KV_SECRET_ID="${KV_SID%/*}"
echo "$KV_SECRET_ID"   # https://<vault>.vault.azure.net/secrets/<certificate name>, with no version
```

**Application Gateway.** 

```bash
az network public-ip create -g "$RG" -n "$AGW_PIP_NAME" -l "$LOCATION" \
  --sku Standard --allocation-method Static

az network application-gateway create -g "$RG" -n "$AGW_NAME" -l "$LOCATION" \
  --sku Standard_v2 --min-capacity 1 --max-capacity 6 \
  --vnet-name "$VNET_NAME" --subnet "$SNET_AGW_NAME" \
  --public-ip-address "$AGW_PIP_NAME" --private-ip-address "$AGW_PRIVATE_IP" \
  --frontend-port 443 --identity "$UAMI_ID" --key-vault-secret-id "$KV_SECRET_ID" \
  --http-settings-protocol Https --http-settings-port 443 --priority 100

az network application-gateway http-listener update -g "$RG" --gateway-name "$AGW_NAME" \
  -n appGatewayHttpListener --frontend-ip appGatewayPrivateFrontendIP

az network application-gateway http-settings update -g "$RG" --gateway-name "$AGW_NAME" \
  -n appGatewayBackendHttpSettings --host-name-from-backend-pool true --timeout 240

az network application-gateway show -g "$RG" -n "$AGW_NAME" \
  --query "{sku:sku.name,min:autoscaleConfiguration.minCapacity,max:autoscaleConfiguration.maxCapacity,frontends:frontendIPConfigurations[].{name:name,private:privateIPAddress,public:publicIPAddress.id},listener:httpListeners[0].{frontend:frontendIPConfiguration.id,protocol:protocol}}" -o json
az network application-gateway ssl-cert list -g "$RG" --gateway-name "$AGW_NAME" --query "[].{name:name,keyVault:keyVaultSecretId}" -o json

AGW_PUBLIC_IP=$(az network public-ip show -g "$RG" -n "$AGW_PIP_NAME" --query ipAddress -o tsv)
curl -sk -m 10 -o /dev/null -w "%{http_code}\n" "https://$AGW_PUBLIC_IP/"   # 000: nothing answers (curl exits 28, a timeout)
```

**Monitoring.** The backend health of the Application Gateway is also the end-to-end availability check: it probes the app through the same path as the clients, so no separate probe is needed (see "Monitoring workspace and notifications" for what stays unwatched).
```bash
AGW_ID=$(az network application-gateway show -g "$AGW_RG" -n "$AGW_NAME" --query id -o tsv)
metric_alert "${AGW_NAME}-unhealthy" "$AGW_ID" "avg UnhealthyHostCount > 0"                                 1 "A backend (a container app) fails the Application Gateway's health probe"
metric_alert "${AGW_NAME}-no-backend" "$AGW_ID" "avg HealthyHostCount < 1"                                 1 "The Application Gateway has no healthy backend: every client gets 502"
metric_alert "${AGW_NAME}-backend-5xx" "$AGW_ID" "total BackendResponseStatus > 10 where HttpStatusGroup includes 5xx" 2 "The backends return 5xx responses"
metric_alert "${AGW_NAME}-failed"    "$AGW_ID" "total FailedRequests > 10"                                  3 "Requests fail at the Application Gateway (502, 504 or a dropped connection)"
```

*Why these:*
- **`UnhealthyHostCount` above 0** is the baseline rule (severity 1): one failing backend is a degraded gateway. **`HealthyHostCount` below 1** is the baseline rule with the severity raised from 3 to 1, because zero healthy backends is a full outage. Phase 2 adds a second member to the same pool, and these rules cover it unchanged.
- **`BackendResponseStatus` filtered to 5xx:** the baseline counts every status. The filter makes the threshold mean "the app is failing", not "the app is busy". The dimension name and value (`HttpStatusGroup`, `5xx`) are Microsoft's. The dimension exists on the metric here, but the `5xx` value was not seen (no backend traffic while the gateway was stopped).
- **`FailedRequests`** counts what the Application Gateway itself could not serve, such as a backend that is up but unreachable.

### 6. DNS for the gateway hostname
`$GW_FQDN` must resolve to the private IP of the Application Gateway (`$AGW_PRIVATE_IP`) on every client, and the client needs a route to that address.

### 7. Role assignments and gateway image
```bash
UAMI_ID=$(az identity show -g "$RG" -n "$UAMI_NAME" --query id -o tsv)
UAMI_CLIENT_ID=$(az identity show -g "$RG" -n "$UAMI_NAME" --query clientId -o tsv)
UAMI_PRINCIPAL_ID=$(az identity show -g "$RG" -n "$UAMI_NAME" --query principalId -o tsv)

ACR_ID=$(az acr show -g "$RG" -n "$ACR_NAME" --query id -o tsv)
ACR_LOGIN_SERVER=$(az acr show -g "$RG" -n "$ACR_NAME" --query loginServer -o tsv)
FOUNDRY_ID=$(az cognitiveservices account show -g "$FOUNDRY_RG" -n "$FOUNDRY_NAME" --query id -o tsv)
PG_HOST=$(az postgres flexible-server show -g "$RG" -n "$PG_NAME" --query fullyQualifiedDomainName -o tsv)
KV_URI=$(az keyvault show -g "$RG" -n "$KV_NAME" --query properties.vaultUri -o tsv)

az role assignment create --assignee-object-id "$UAMI_PRINCIPAL_ID" --assignee-principal-type ServicePrincipal \
  --role AcrPull --scope "$ACR_ID"
az role assignment create --assignee-object-id "$UAMI_PRINCIPAL_ID" --assignee-principal-type ServicePrincipal \
  --role "Foundry User" --scope "$FOUNDRY_ID"

# The gateway needs linux/amd64; build in ACR (also works from an arm64 Mac)
az acr build -r "$ACR_NAME" --platform linux/amd64 -t "${IMAGE_NAME}:${IMAGE_TAG}" \
  --build-arg CLAUDE_VERSION="$CLAUDE_VERSION" --build-arg CLAUDE_SHA256="$CLAUDE_SHA256" gateway/

az role assignment list --assignee "$UAMI_PRINCIPAL_ID" --all --query "[].{role:roleDefinitionName,scope:scope}" -o table
az acr repository show-tags -n "$ACR_NAME" --repository "$IMAGE_NAME" -o tsv
```

### 8. Container Apps environment (internal, zone-redundant)
```bash
SNET_ACA_ID=$(az network vnet subnet show -g "$RG" --vnet-name "$VNET_NAME" -n "$SNET_ACA_NAME" --query id -o tsv)
LAW_CUSTOMER_ID=$(az monitor log-analytics workspace show -g "$RG" -n "$LAW_NAME" --query customerId -o tsv)
LAW_KEY=$(az monitor log-analytics workspace get-shared-keys -g "$RG" -n "$LAW_NAME" --query primarySharedKey -o tsv)
az containerapp env create -g "$RG" -n "$ACA_ENV" -l "$LOCATION" \
  --infrastructure-subnet-resource-id "$SNET_ACA_ID" --internal-only true \
  --zone-redundant --logs-destination log-analytics \
  --logs-workspace-id "$LAW_CUSTOMER_ID" --logs-workspace-key "$LAW_KEY"
ACA_ENV_DOMAIN=$(az containerapp env show -g "$RG" -n "$ACA_ENV" --query properties.defaultDomain -o tsv)
ACA_ENV_STATIC_IP=$(az containerapp env show -g "$RG" -n "$ACA_ENV" --query properties.staticIp -o tsv)
APP_FQDN="${APP_NAME}.${ACA_ENV_DOMAIN}"

# An internal environment has no public DNS: create a private zone named after its default domain
VNET_ID=$(az network vnet show -g "$RG" -n "$VNET_NAME" --query id -o tsv)
az network private-dns zone create -g "$RG" -n "$ACA_ENV_DOMAIN"
az network private-dns record-set a add-record -g "$RG" -z "$ACA_ENV_DOMAIN" -n "*" -a "$ACA_ENV_STATIC_IP"
az network private-dns record-set a add-record -g "$RG" -z "$ACA_ENV_DOMAIN" -n "@" -a "$ACA_ENV_STATIC_IP"
az network private-dns link vnet create -g "$RG" -z "$ACA_ENV_DOMAIN" -n "${VNET_NAME}-link" \
  -v "$VNET_ID" --registration-enabled false
```
Creation takes a few minutes. Check the result:
```bash
az containerapp env show -g "$RG" -n "$ACA_ENV" \
  --query "{state:properties.provisioningState,zoneRedundant:properties.zoneRedundant,internal:properties.vnetConfiguration.internal,staticIp:properties.staticIp,domain:properties.defaultDomain}" -o json
az network private-dns link vnet list -g "$RG" -z "$ACA_ENV_DOMAIN" \
  --query "[].{name:name,state:virtualNetworkLinkState,vnet:virtualNetwork.id}" -o table
az network private-dns record-set a list -g "$RG" -z "$ACA_ENV_DOMAIN" \
  --query "[].{name:name,ip:aRecords[0].ipv4Address}" -o table
```

*Why:*
- **`--internal-only`:** gives the environment a private IP, which Claude Code requires. The ingress is never reachable from the internet.

### 9. Entra app registration
```bash
TENANT_ID=$(az account show --query tenantId -o tsv)
ENTRA_CLIENT_ID=$(az ad app create --display-name "$ENTRA_APP_NAME" --sign-in-audience AzureADMyOrg \
  --web-redirect-uris "https://${GW_FQDN}/oauth/callback" --enable-id-token-issuance true \
  --optional-claims @docs/setup/optional-claims.json --query appId -o tsv)
az ad app update --id "$ENTRA_CLIENT_ID" --set groupMembershipClaims=SecurityGroup

az ad sp create --id "$ENTRA_CLIENT_ID"

GRAPH=00000003-0000-0000-c000-000000000000
PERMS=""
for s in openid profile email offline_access; do
  id=$(az ad sp show --id "$GRAPH" --query "oauth2PermissionScopes[?value=='$s'].id | [0]" -o tsv)
  PERMS="$PERMS ${id}=Scope"
done
az ad app permission add --id "$ENTRA_CLIENT_ID" --api "$GRAPH" --api-permissions $PERMS
az ad app permission admin-consent --id "$ENTRA_CLIENT_ID" \
  || echo "needs a directory admin (Global or Cloud Application Administrator): ask one to run the command above"

# The secret is shown only once, so write it straight to the gitignored env.local.sh (sourced by env.sh)
az ad app credential reset --id "$ENTRA_CLIENT_ID" --display-name gateway --years 1 \
  --query "join('', ['export ENTRA_CLIENT_SECRET=\"', password, '\"'])" -o tsv >> docs/setup/env.local.sh
chmod 600 docs/setup/env.local.sh
source docs/setup/env.sh

# The container app reads the secret from the vault (step 10)
az keyvault secret set --vault-name "$KV_NAME" -n oidc-client-secret --value "$ENTRA_CLIENT_SECRET" -o none
```

*Why:*
- **Client secret:** the gateway uses it to redeem the sign-in code. It is stored in the vault as `oidc-client-secret`, and the container app references it there. A reset without `--append` replaces any earlier secret, so a rerun leaves no unreadable one.

### 10. Render the config and create the container app
```bash
export GW_FQDN TENANT_ID ENTRA_CLIENT_ID PG_HOST GROUP_DEVS_ID GROUP_RESTRICTED_ID GROUP_ADMINS_ID
scripts/render.sh gateway/gateway.yaml.tmpl gateway/gateway.yaml
GATEWAY_YAML_B64=$(base64 < gateway/gateway.yaml | tr -d '\n')

az containerapp create -g "$RG" -n "$APP_NAME" --environment "$ACA_ENV" \
  --image "${ACR_LOGIN_SERVER}/${IMAGE_NAME}:${IMAGE_TAG}" \
  --user-assigned "$UAMI_ID" --registry-server "$ACR_LOGIN_SERVER" --registry-identity "$UAMI_ID" \
  --ingress external --target-port 8080 --allow-insecure false \
  --min-replicas 3 --max-replicas 6 --cpu 1.0 --memory 2Gi \
  --scale-rule-name cpu --scale-rule-type cpu --scale-rule-metadata type=Utilization value=70 \
  --termination-grace-period 150 \
  --secrets "gateway-yaml-b64=${GATEWAY_YAML_B64}" \
            "oidc-client-secret=keyvaultref:${KV_URI}secrets/oidc-client-secret,identityref:${UAMI_ID}" \
            "session-jwt-secret=keyvaultref:${KV_URI}secrets/session-jwt-secret,identityref:${UAMI_ID}" \
            "pg-password=keyvaultref:${KV_URI}secrets/pg-password,identityref:${UAMI_ID}" \
            "admin-write-key=keyvaultref:${KV_URI}secrets/admin-write-key,identityref:${UAMI_ID}" \
  --env-vars "GATEWAY_YAML_B64=secretref:gateway-yaml-b64" "OIDC_CLIENT_SECRET=secretref:oidc-client-secret" \
             "SESSION_JWT_SECRET=secretref:session-jwt-secret" "PG_PASSWORD=secretref:pg-password" \
             "ADMIN_WRITE_KEY=secretref:admin-write-key" "AZURE_CLIENT_ID=${UAMI_CLIENT_ID}" \
             "CLAUDE_CONFIG_DIR=/tmp/.claude" "CLAUDE_GATEWAY_DRAIN_TIMEOUT_MS=120000"

APP_FQDN=$(az containerapp show -g "$RG" -n "$APP_NAME" --query properties.configuration.ingress.fqdn -o tsv)
echo "$APP_FQDN"   # <app>.<environment default domain>, the name the DNS zone from step 8 resolves

# Health probes can only be set through YAML: export the app, insert gateway/probes.yaml under the container, apply.
az containerapp show -g "$RG" -n "$APP_NAME" -o yaml \
  | perl -pe 'BEGIN { local $/; open F, "<", "gateway/probes.yaml" or die; $p = <F>; } $_ .= $p if $_ eq "      name: $ENV{APP_NAME}\n"' \
  > gateway/app.yaml
az containerapp update -g "$RG" -n "$APP_NAME" --yaml gateway/app.yaml

az containerapp revision list -g "$RG" -n "$APP_NAME" --query "[].{name:name,active:properties.active,health:properties.healthState,replicas:properties.replicas}" -o table   # Healthy, 3 replicas
az containerapp replica list -g "$RG" -n "$APP_NAME" --query "[].{name:name,state:properties.runningState}" -o table   # all Running
az containerapp logs show -g "$RG" -n "$APP_NAME" --tail 40 --format text   # "claude gateway listening", "readiness: /readyz keeps reporting ready for up to 180s"

# Register the app as the Application Gateway's backend and wait for it to report healthy
az network application-gateway address-pool update -g "$AGW_RG" --gateway-name "$AGW_NAME" \
  -n "$AGW_POOL" --servers "$APP_FQDN"
az network application-gateway show-backend-health -g "$AGW_RG" -n "$AGW_NAME" \
  --query "backendAddressPools[].backendHttpSettingsCollection[].servers[].{address:address,health:health,log:healthProbeLog}" -o json   # Healthy, "Received 200 status code"
```

`scripts/render.sh` replaces every `@@NAME@@` token in the template, YAML comments included. It stops if the variable is unset or empty, so set even a token that you only mention in a comment. Edit the template, never the rendered `gateway.yaml`.

*Why each secret / env var exists:*

| Variable | Why it is needed |
| --- | --- |
| `GATEWAY_YAML_B64` | The whole configuration as one value, decoded at start: no secret volume, no quoting issues. |
| `OIDC_CLIENT_SECRET` | Required: redeems the Entra sign-in code. |
| `SESSION_JWT_SECRET` | Required: `session.jwt_secret` signs the bearer tokens issued after sign-in. The gateway does not boot without it. |
| `PG_PASSWORD` | Required: Postgres login. |
| `ADMIN_WRITE_KEY` | Optional: only for the spend-cap script (step 12). To remove it, drop it and the `admin.write_keys` entry. Admins in `admin_groups` can still call the admin API with their token. |
| `AZURE_CLIENT_ID` | Selects the user-assigned identity for Foundry calls. |
| `CLAUDE_CONFIG_DIR` | The gateway needs a writable state directory. |
| `CLAUDE_GATEWAY_DRAIN_TIMEOUT_MS` | How long a stopping replica lets in-flight requests (long streamed responses) finish. The default is 25 s. This guide sets 120 s, below the container termination grace period (see below), so the drain is never cut short. |

- **Probes:** `/healthz` is liveness (restart a hung replica) and `/readyz` is readiness (take a replica out of rotation). Startup uses `/healthz` for up to two minutes, enough for a replica that waits for another to finish the database migration. Liveness and readiness start after startup passes. `/readyz` stays green for `store.readiness_grace_seconds` (180 s in `gateway.yaml.tmpl`) after Postgres stops answering, so a failover does not remove every replica at once. Keep the value as low as the measured failover allows. Spend caps are not enforced while a replica is ready but the database is down, unless `enforcement.fail_closed_on_error` is set.
- **`trusted_proxies`:** the gateway trusts `X-Forwarded-For` only when the TCP peer is listed. List two hops: the Application Gateway subnet, and `100.100.0.0/17`. Container Apps reserves that range for its infrastructure on workload-profile environments (see [virtual network configuration](https://learn.microsoft.com/azure/container-apps/custom-virtual-networks)). The ingress proxy runs there, **not** in your environment subnet. Without both entries, every developer appears to come from the proxy address. They then share one bucket of the per-IP sign-in rate limits (`device_verify`: 10 attempts per 10 minutes, `device_authorization`: 30), and audit events record the proxy address. The log warns `request from 100.100.x.x carried an X-Forwarded-For header, but … is not in listen.trusted_proxies` once per start.

The policies in `gateway.yaml.tmpl` (model lists, denied commands, MCP and plugin allow-lists, `admin.blocked_message`) are sample values. Replace them with your own before use.

**Monitoring.** Platform metrics watch the app. The audit events of the gateway are in the console log (table `ContainerAppConsoleLogs_CL`, a few minutes after they are written). You search them. No alert uses them.
```bash
APP_ID=$(az containerapp show -g "$RG" -n "$APP_NAME" --query id -o tsv)
# Platform metrics. CpuPercentage and MemoryPercentage are relative to the replica's own CPU and memory limit, so the thresholds do not change with the size.
metric_alert "${APP_NAME}-no-replica" "$APP_ID" "max Replicas < 1"                                    1 "The container app has no running replica"
metric_alert "${APP_NAME}-restarts"   "$APP_ID" "max RestartCount > 3"                                2 "A replica restarted more than 3 times: a crash loop, a failing probe or the database refusing the connection"
metric_alert "${APP_NAME}-5xx"        "$APP_ID" "total Requests > 10 where StatusCodeCategory includes 5xx" 2 "The container app returns 5xx responses"
metric_alert "${APP_NAME}-cpu"        "$APP_ID" "avg CpuPercentage > 80"                              2 "Replica CPU above 80% of its limit: replicas are at their limit and scale-out is not keeping up"
metric_alert "${APP_NAME}-memory"     "$APP_ID" "avg MemoryPercentage > 80"                           2 "Replica memory above 80% of its limit: open requests hold memory while they stream"
```

To change the config later: re-render, run `az containerapp secret set ... --secrets "gateway-yaml-b64=..."`, then run `az containerapp revision restart`. Check the boot log for `claude gateway listening`.

### 11. Verify the gateway
```bash
curl -sS -o /dev/null -w "%{http_code}\n" "https://${GW_FQDN}/healthz"   # 200
curl -sS -o /dev/null -w "%{http_code}\n" "https://${GW_FQDN}/readyz"    # 200 once Postgres, OIDC and upstream are up
curl -sS "https://${GW_FQDN}/protocol" | head
az containerapp logs show -g "$RG" -n "$APP_NAME" --tail 100
```
In the logs, expect `claude gateway listening`, `client IPs: X-Forwarded-For via listen.trusted_proxies (2 entries)` and no warning that `100.100.x.x` "is not in listen.trusted_proxies" (that means the ingress proxy range is missing from the list, step 10). The warning `access_control.allow_cidrs is empty` is harmless (see the `allow_cidrs` note in step 10).

If it fails: a timeout means no route to the address range (VPN connected?) or the hostname does not resolve to `$AGW_PRIVATE_IP`.  
A certificate error means the client does not trust the issuing CA.  
A 502 means the Application Gateway backend is not `Healthy` (`az network application-gateway show-backend-health`, step 10).

### 12. Spend caps
**Build your own script or pipeline to manage the caps.** [`scripts/set-spend-limits.sh`](../../scripts/set-spend-limits.sh) is only an example of calling the gateway admin API. It sets sample amounts and is not a deployment tool. Write a script or pipeline of your own that holds the amounts you want, applies them through the admin API (`/v1/organizations/spend_limits`) and runs again whenever the caps or the database change. Keep the desired caps in source control, and keep the admin key in your secret store. The example below shows the calls.
```bash
export GW_FQDN GROUP_DEVS_ID GROUP_RESTRICTED_ID GATEWAY_ADMIN_KEY
scripts/set-spend-limits.sh   # three limits created, then "effective caps" with an empty "data" list
```
Check the stored limits (three entries: the organization, devs and restricted):
```bash
curl -sS "https://${GW_FQDN}/v1/organizations/spend_limits" -H "x-api-key: ${GATEWAY_ADMIN_KEY}"
```

### 13. Client configuration
Every client machine needs managed settings that point Claude Code at the gateway, and trust in the listener certificate.

**a. Managed settings.** Claude Code reads them at startup, and they force gateway sign-in, so developers cannot sign in another way. Deploy three keys through your MDM:

| Key | Value |
| --- | --- |
| `forceLoginMethod` | `gateway` |
| `forceLoginGatewayUrl` | `https://$GW_FQDN` |
| `parentSettingsBehavior` | `merge` |

Where each mechanism stores the policy (same keys everywhere):
- **macOS:** a configuration profile in the `com.anthropic.claudecode` managed preferences domain.
- **Windows:** the JSON as a `REG_SZ` value named `Settings` under `HKLM\SOFTWARE\Policies\ClaudeCode`.
- **Machines without MDM:** `managed-settings.json` in `/Library/Application Support/ClaudeCode/` (macOS), `/etc/claude-code/` (Linux) or `C:\Program Files\ClaudeCode\` (Windows).

Starter templates are in the Anthropic [MDM examples](https://github.com/anthropics/claude-code/tree/main/examples/mdm) (Jamf, Intune, Group Policy).  
See "Where each mechanism stores the policy" in the [managed settings documentation](https://code.claude.com/docs/en/managed-settings). Render the JSON for the MDM payload:
```bash
export GW_FQDN
scripts/render.sh client/managed-settings.json.tmpl client/managed-settings.json
```
**To test on one machine** without MDM, copy the file into the system directory (macOS shown). This is a test, not a deployment: nothing keeps the copy current.
```bash
sudo mkdir -p "/Library/Application Support/ClaudeCode"
sudo cp client/managed-settings.json "/Library/Application Support/ClaudeCode/managed-settings.json"
```
Inside Claude Code, `/status` shows the managed source on its `Setting sources` line.

**b. Sign in.** Start `claude` in a **new** session, run `/login`, choose **Cloud gateway** and accept the certificate-fingerprint prompt. The browser then signs in with Entra. If the machine was signed in to another gateway, run `claude auth logout` first, or Claude Code keeps the old credentials and ignores the new URL.

**c. Claude Desktop.** You configure Desktop separately, with one key, `bootstrapUrl`. Without it, Desktop stays signed in to an Anthropic account. Its Code tab (which runs Claude Code and obeys the managed settings from 13a) fails with `Not signed in to the Cloud gateway`, and `/login` there offers the Anthropic sign-in.

1. **Gateway side (already in `gateway.yaml.tmpl`).** The catch-all policy has a `desktop` block, which opts every policy in (`/user/bootstrap` returns 404 for a policy without one), and `serve_to_desktop: true`, which serves the `cli` policy to the Code tab. This needs Claude Code 2.1.203 or later in the gateway image. Desktop needs 1.10628.0 or later for `bootstrapUrl` and 2.9939.2 or later for the Code tab.
2. **Deliver `bootstrapUrl` and nothing else:** `https://$GW_FQDN/user/bootstrap`. Leave `bootstrapOidc` and the header keys unset. The gateway is its own authorization server, so Desktop uses the CLI device-code flow (Entra in the browser) and reuses that sign-in for inference.
   - **With MDM:** a profile in the `com.anthropic.claudefordesktop` domain (macOS), the `HKLM` policy (Windows) or `/etc/claude-desktop` (Linux), with `bootstrapUrl` as a string. Add `disableDeploymentModeChooser: true`, so a user cannot move the device to another organization. Desktop trusts machine-scoped delivery without a prompt. Keys, paths and the in-app export are on [Desktop MDM](https://claude.com/docs/third-party/claude-desktop/mdm) and [bootstrap](https://claude.com/docs/third-party/claude-desktop/bootstrap).
   - **Without MDM (a test machine):** render the file and import it.
     ```bash
     export GW_FQDN
     scripts/render.sh client/desktop-config.json.tmpl client/desktop-config.json
     ```
     Quit Desktop. If it is signed in to an Anthropic account, sign out and stay on the login screen. Choose Help → Troubleshooting → Enable Developer Mode → Developer → Configure Third-Party Inference… → Import configuration, and select `client/desktop-config.json`. A value from a local file asks for consent ("Apply settings from your organization?"). To skip that dialog, add `"trustBootstrapDelivery": true` to the file. The window is read-only on a machine with a managed profile.
3. **Sign in.** Relaunch Desktop. The login screen starts the gateway sign-in (a code and the browser, then Entra). The Code tab then has a gateway session, if the Mac has the Claude Code managed settings (13a) and reaches the gateway over HTTPS on the private network with a trusted certificate (13b).
4. **Check.** The gateway log shows `device.authorize`, `session.mint` and `desktop_bootstrap.serve` for the user. `desktop_bootstrap.denied` names the reason (`not_configured`, `policy_not_opted_in`, `no_policy_matched`). The Desktop log is `~/Library/Logs/Claude-3p/main.log` (macOS). The model list must match the user policy. `WebFetch` and `WebSearch` are off where the policy denies them. Scoped rules like `Bash(curl *)` and hooks have no Desktop equivalent and are left out.
5. **Policy changes** reach Desktop at the next start, or within 10 minutes while it is open (some settings show a **Relaunch Claude Desktop** card).
6. **Connectors.** "Made by Anthropic" connectors are not available with a third-party provider. Every other directory connector works as a `managedMcpServers` entry (`transport`, not `type`). A `server:` entry switches on the built-ins (`microsoft365`, `websearch`, `github`). OAuth connectors redirect to `http://127.0.0.1:53280/callback` unless the entry sets `callbackPort` or `callbackHost`. The Slack entry uses `callbackHost: localhost` (not tested).
7. **Plugin marketplaces.** Each device fetches a marketplace with `git`. Nothing syncs from a GitHub app, so the gateway cannot lend its own access. Desktop skips plugins whose code lives in another repository (figma, atlassian and slack in the official marketplace, so they are `managedMcpServers` entries). `auto_install` or `required` needs a pinned commit SHA. Credential kinds:

   | Kind | How it works | Needs |
   | --- | --- | --- |
   | `anonymous` | No credential | A public repository |
   | `userGit` | The git credentials already on the device | Read access for every user (a user without it cannot clone) |
   | `credentialHelper` | A script on every device prints a token used as the git password | The script, delivered by device management, and a read-only token or GitHub App installation token |
   | `inferenceCredential` | For an HTTPS marketplace on the gateway origin, sends the same bearer as inference | A host on the gateway origin that serves the marketplace (the gateway hosts no files). Whether the gateway accepts this credential is unverified |

**d. Claude Desktop through the Enterprise Admin Console (alternative to d).** Anthropic hosts a configuration service for Desktop 3P. An Owner or Primary Owner edits it at claude.ai under *Organization settings > Desktop 3P*. It replaces the bootstrap delivery in c, not the gateway. Inference, sign-in, spend caps and the audit log stay on the gateway, and Anthropic never connects to it. Anthropic stores the user list, groups, administrator roles and the saved configuration, not prompts, tokens or plugin content.
- **Pages:** Connection (provider, endpoint, sign-in, model list, "require this organization", `forceLoginOrgUUID`), Capabilities (Unified Claude, data import), Connectors (managed MCP servers), Plugins (marketplaces), Telemetry & updates (OpenTelemetry, usage analytics, re-check interval), Limits (per-user token limit, session retention), Appearance, and per-group Permission policies (ranked; the highest-ranked policy that sets a key wins, MCP servers are combined). Save the Connection page first. You cannot set `bootstrapUrl` there, and the Claude API provider is not available.
- **Onboarding a user:** the user signs in to Claude Desktop with the work email (Entra single sign-on, or an invitation for a test user), accepts the restart, then signs in to the gateway. The app re-checks the configuration every 10 minutes, and most changes need a relaunch. A pilot with one invited test user leaves everyone else on bootstrap.
- **Network:** each device must reach `api.anthropic.com` (at launch and every 10 minutes), `claude.ai` and `hcaptcha.com` over the public internet, and the gateway over the private route. If Anthropic is unreachable at launch, Desktop opens with a "Configuration sync issue" and cannot reach the gateway. If the gateway is unreachable, only inference fails. The gateway certificate must chain to a trusted CA and be sent with its full chain, or Chat and Cowork (which run through Claude Code) fail with `UNABLE_TO_VERIFY_LEAF_SIGNATURE`.
- **MDM is still needed, in small part:** a machine-level profile with `forceLoginOrgUUID` (from Connection > Desktop sign-in) keeps devices on your organization. The CA and name resolution must reach the device as before. Remove every profile or local file that carries `bootstrapUrl`. A profile with any key other than the app-behavior keys and `forceLoginOrgUUID` wins over the console until the user moves the device by signing in with Claude. `deploymentMode` or `disableDeploymentModeChooser: true` makes the profile the whole configuration (this is also the rollback; keep a restricting key in it). **The console does not cover the managed settings of Claude Code (13a).** Deliver them as before.
- **Differences from bootstrap:** two group systems (the gateway matches Entra groups, the console uses its own; keep both aligned). The console does not deliver the model list and the Code-tab values that the gateway derives (denied tools, egress list), so set equivalents there. The console `managedMcpServers` is separate from the gateway `desktop` block and the Claude Code `cli` block. You can load connectors and marketplaces with *Import configuration* from the bootstrap response. Console devices do not use the `desktop` block. Keep it while any device uses bootstrap.
- **Limits and telemetry:** the app counts the token limit (`inferenceMaxTokensPerWindow`, `inferenceTokenWindowHours` from 1 to 720, `inferenceTokenWarningPercent`) on the device, so it is not the gateway spend cap. Usage analytics is optional, off by default and held by Anthropic. A console device never fetches the bootstrap response, so the gateway OpenTelemetry endpoint is not pushed to it. Set the collector (an `https://` endpoint) on the Telemetry & updates page.

### 14. Check policies and caps

| Test | Expected |
| --- | --- |
| Sign in as a user in the devs and admins groups | Login succeeds. Only Sonnet |
| Sign in as a user in the restricted group | Login succeeds. Only Haiku. `WebFetch`/`WebSearch` denied. Any prompt returns `429 billing_error` |
| User in none of the three groups | Sign-in rejected (generic browser error; the gateway log has `session.mint` `result: fail`, `user is not a member of an allowed group`) |
| Devs prompt | Reaches the Upstream. If the Foundry resource has no deployment with the configured name, the gateway log shows `foundry upstream 404 DeploymentNotFound` |
| `Bash(curl ...)`, `git push` | Denied by managed permissions (visible in `/permissions`; you cannot exercise them without a model) |
| Devs: `/mcp` and `/plugin` | `microsoft-learn` under Managed MCPs and `security-guidance` installed, both pushed by the devs policy |
| Unlisted MCP server | Blocked. Devs get only Microsoft Learn MCP |
| Claude Desktop with `bootstrapUrl` set, signed in as each user | Sign-in works. The model list matches the user policy. `WebFetch`/`WebSearch` are disabled for restricted |
| `curl https://$GW_FQDN/user/bootstrap` without a token | Rejected: `401 authentication_error` |
| `GET /v1/organizations/spend_limits/effective` with `x-api-key` | Shows resolved caps (empty until a request has been priced) |

A user in two policy groups gets the first matching policy in list order (restricted before devs). Spend caps combine, and the most restrictive wins.

## Availability and recovery

What each failure does and how the deployment recovers:

| Failure | Effect | Recovery |
| --- | --- | --- |
| Replica or node crash | In-flight streams on it drop. Developers retry. | The platform reschedules. Ingress routes to the other replicas. |
| Availability zone outage | One replica, an Application Gateway instance and possibly the Postgres primary are lost. | The rest carry on. Postgres fails over to the standby in about 2 minutes. |
| Postgres failover | New sign-ins fail. Existing sessions keep working (tokens are validated locally). By default `/readyz` fails on every replica at once. | Set `store.readiness_grace_seconds` (180 in the template) longer than the failover, to keep replicas in rotation. Spend is unmetered meanwhile unless `enforcement.fail_closed_on_error: true`. |
| Bad release | The new revision rolls out to all replicas. | Deploy the previous image tag and configuration. Migrations are append-only. Remove config keys that the newer version introduced first. |
| Certificate expiry or rotation | Every Developer must trust the new fingerprint. | Renew in the vault before expiry (the Application Gateway picks up a new version within about four hours) and tell Developers (see "Application Gateway and TLS certificate"). |
| Key Vault unreachable, or the certificate deleted or disabled | The Application Gateway disables its HTTPS listener when it cannot read or find the certificate, so every client fails (how long it keeps serving the installed one is to confirm). A replica that cannot read its secrets cannot start, so a restart or scale-out fails too; running replicas keep serving. | Restore access or recover the certificate (soft delete and purge protection allow it). The Key Vault availability and backend-health alerts raise it (see step 4 and "Application Gateway and TLS certificate", Monitoring). |
| Entra outage | New sign-ins fail. Sessions work until `session.ttl_hours`. | Decide whether a longer TTL is acceptable. |
| Registry outage | Running replicas are unaffected. A new replica, revision or reschedule cannot pull the image. | Keep at least three replicas so a zone loss needs no pull. Keep the image digest from the build to push it elsewhere. |
| Upstream outage or throttling | 429 or 5xx from Foundry. | There is no fallback Upstream by design. Developers see errors until it recovers. Manage rate limits through the Foundry deployment quota. |
| Environment lost (gateway, VNET and database still up) | The probe fails on every backend. | An outage until you recreate the environment from this guide. Phase 2 makes it automatic. |
| Database or its regional service lost (gateway and VNET up) | Sign-ins fail. `/readyz` fails on every backend once the grace period ends. | Promote the read replica in region B (Phase 2; "Runbook: fail over the database"). Without a replica or geo-redundant backup, bootstrap a new database. |
| Region lost | Everything is down, including the hub VPN gateway if it is in the same region. | Not covered and accepted. You can recover the data elsewhere (Phase 2 read replica, or geo-redundant backup), but nothing serves clients until a gateway exists there ("Database recovery beyond a zone"). |
| Data loss or corruption | Caps and spend counters are lost. | Point-in-time restore (35 days). Rebuild caps with step 12. |
| Unexpected stop of the database | 500 on login, `/readyz` 503. | Make sure that no governance job targets the subscription. The `is_db_alive` alert raises it (see "PostgreSQL", Monitoring). The Activity log names who stopped it. |

### Database recovery beyond a zone
What each failure needs from `store.postgres_url` of the gateway (one host):

| Failure | Recovery | Gateway configuration change | Data |
| --- | --- | --- | --- |
| Zone, or the primary host | Zone-redundant HA, automatic. DNS is updated so the same server name points at the standby. | **None.** The replicas reconnect to the same name. `store.readiness_grace_seconds` bridges the 1 to 2 minutes. | None lost |
| Corruption or a bad change, region still up | Point-in-time restore creates a new server **in the same region**. | A new server name, unless you move a virtual endpoint to it. | Up to the chosen restore point |
| Database or region lost, cross-region read replica (Phase 2) | Promote it to primary (forced when the region is down), then **enable HA by hand**: a promotion leaves the server without it. | **None** with the writer virtual endpoint as the URL, because it repoints to the promoted server. Promoting to an independent server keeps the replica's own name and needs a new URL in every environment. | Lost writes about equal the replication lag |
| Region lost, geo-redundant backup (create-time, needs a region that offers it with a pair) | Geo-restore into the **paired region** (`az postgres flexible-server geo-restore`). It works while the source region is down. Backups copy asynchronously, so up to about 1 hour of data is lost, with no point-in-time choice, and it takes minutes to hours. With private access, the new server needs a different VNET in the paired region with its own delegated subnet. | **Manual.** The restored server is a new, independent server with a new name: set `store.postgres_url` to it and deploy a new revision in every surviving environment. | Up to about 1 hour |
| Region lost, **no** replica and no geo-redundant backup | Backups live in the source region and cannot be restored elsewhere. Bootstrap a new empty server in another region. | A new server name and a new revision. | Everything in the database, unless a scheduled `pg_dump` went to storage in another region |

Sources: <https://learn.microsoft.com/azure/postgresql/high-availability/concepts-high-availability>, <https://learn.microsoft.com/azure/postgresql/high-availability/how-to-configure-high-availability#limitations-and-considerations>, <https://code.claude.com/docs/en/claude-apps-gateway-deploy> (Postgres, Outage behavior, Upgrades).

## Phase 2: a second region
Region B is a second active backend plus a read replica of the database, the dashed part of the diagram. The one Application Gateway in region A fronts both environments from one backend pool, so B has no gateway, hostname or certificate. B holds a VNET (peered with VNET A), a Container Apps subnet and environment that runs the same app with three replicas, a delegated Postgres subnet with a read replica, and the private DNS zone links they need. B shares the gateway, hostname, listener certificate, registry, Foundry resource, Entra and `session.jwt_secret` with A. It also shares the database: one primary with its standby, reached through a writer virtual endpoint. The replica is an asynchronous copy of the primary, not a second writer.

**Whether it is worth it.** B covers two things:
- **The loss of environment A**, or of the Container Apps platform in region A, while the gateway, VNET and database survive. A second environment in region A covers this too, without cross-region latency or peering charges. B adds isolation only from a regional Container Apps problem.
- **The loss of the database or of its regional service**, by promoting the replica by hand ("Runbook: fail over the database"). This needs no geo-redundant backup.

B does not cover the loss of the gateway or VNET A, a full region A outage (the hub VPN gateway is usually in that region, so VPN clients also lose their path). That needs a gateway in B with the same certificate plus a DNS change, and a VPN path in B. Decide with the customer.

**What to accept:**
- **The database stays a shared dependency.** One primary means no split state for sign-in grants, rate-limit counters and spend counters. But every database round trip from B crosses regions, which adds latency to sign-in and, with spend limits on, to inference requests. Replicas in both environments times `store.max_connections` must stay below the `max_connections` of the server. Both environments fail `/readyz` together during a Postgres failover, so `store.readiness_grace_seconds` covers both. The standby handles a zone loss. Losing the database takes both environments down until you promote the replica.
- **Environment failover is automatic. Database failover is not.** The Application Gateway round-robins across healthy members and drops one that fails the probe. There is no weight or priority, so about half of the requests land on B and pay the cross-region cost. If every member is unhealthy, clients fail. Azure never promotes the replica on its own: someone must run the runbook.
- **No registry or Foundry in B.** If the registry is down with region A, B keeps its running replicas but cannot start new ones. B calls the same Foundry resource over the Internet path, so if that resource is in region A, B does not help in a platform-wide outage there.

### Before you start
- **Choose region B.** It needs three availability zones, Container Apps with workload profiles and zone-redundant environments, and PostgreSQL Flexible Server in the tier and size of the primary, with zone-redundant high availability (to protect the promoted server). Pick one close to region A: database round trips from B and replication cross regions.
- **The primary must be running** (`Ready`, not stopped) when you create the replica. The replica must keep its tier and storage size. When you scale later, change the replica first for a scale up and the primary first for a scale down.
- **Choose the address range of VNET B.** It must overlap neither VNET A, the hub, nor any network peered with them. Size its subnets like those of region A.

### B1. Region B settings
Add these to `docs/setup/env.sh` and `env.sh.example`, then source it again:
```bash
export LOCATION_B=""                       # region B
export RG_B="${RG}-b"                      # its own resource group, see Why
export VNET_B_NAME="${PREFIX}-vnet-b"
export VNET_B_CIDR=""                      # see "Before you start"
export SNET_ACA_B_NAME="snet-aca"
export SNET_ACA_B_CIDR=""                  # /27 or larger, like region A's
export SNET_PG_B_NAME="snet-pg"
export SNET_PG_B_CIDR=""                   # delegated to Postgres, sized like region A's
export ACA_ENV_B="${PREFIX}-aca-env-b"
export PG_REPLICA_NAME="${PG_NAME}-b"      # the replica's server name, unique across Azure
export PG_VE_NAME="${PREFIX}-pg-ve"        # base name of the virtual endpoints, unique across Azure
# Filled in by the steps below
export PG_WRITER_HOST=""
export ACA_ENV_B_DOMAIN=""
export ACA_ENV_B_STATIC_IP=""
export APP_FQDN_B=""
```
Check what region B offers (the same commands as the "Region" prerequisite, with `$LOCATION_B`):
```bash
source docs/setup/env.sh
LOCATION_B_NAME=$(az account list-locations --query "[?name=='$LOCATION_B'].displayName" -o tsv)
az account list-locations --query "[?name=='$LOCATION_B'].{name:displayName,zones:length(availabilityZoneMappings)}" -o table   # 3 zones
az provider show --namespace Microsoft.App --query "resourceTypes[?resourceType=='managedEnvironments'] | [0].locations" -o tsv | grep -cx "$LOCATION_B_NAME"   # 1
az containerapp env workload-profile list-supported -l "$LOCATION_B" --query '[0].name' -o tsv   # a profile name
az postgres flexible-server list-skus -l "$LOCATION_B" \
  --query "[0].supportedServerEditions[?name=='$PG_TIER'] | [0].supportedServerSkus[?name=='$PG_SKU'] | [0].supportedHaMode" -o tsv   # a pricing warning, then ZoneRedundant among the modes
```

### B2. VNET B with its Container Apps and Postgres subnets
```bash
az group create --name "$RG_B" --location "$LOCATION_B"
az network vnet create -g "$RG_B" -n "$VNET_B_NAME" -l "$LOCATION_B" \
  --address-prefixes "$VNET_B_CIDR" \
  --subnet-name "$SNET_ACA_B_NAME" --subnet-prefixes "$SNET_ACA_B_CIDR"
az network vnet subnet update -g "$RG_B" --vnet-name "$VNET_B_NAME" -n "$SNET_ACA_B_NAME" \
  --delegations Microsoft.App/environments --default-outbound-access true
az network vnet subnet create -g "$RG_B" --vnet-name "$VNET_B_NAME" -n "$SNET_PG_B_NAME" \
  --address-prefixes "$SNET_PG_B_CIDR" --delegations Microsoft.DBforPostgreSQL/flexibleServers

SNET_ACA_B_ID=$(az network vnet subnet show -g "$RG_B" --vnet-name "$VNET_B_NAME" -n "$SNET_ACA_B_NAME" --query id -o tsv)
SNET_PG_B_ID=$(az network vnet subnet show -g "$RG_B" --vnet-name "$VNET_B_NAME" -n "$SNET_PG_B_NAME" --query id -o tsv)
az network vnet subnet list -g "$RG_B" --vnet-name "$VNET_B_NAME" \
  --query "[].{name:name,cidr:addressPrefix,delegation:delegations[0].serviceName,defaultOutbound:defaultOutboundAccess}" -o table
```

### B3. Peer VNET B with VNET A
```bash
VNET_ID=$(az network vnet show -g "$RG" -n "$VNET_NAME" --query id -o tsv)
VNET_B_ID=$(az network vnet show -g "$RG_B" -n "$VNET_B_NAME" --query id -o tsv)

az network vnet peering create -g "$RG" -n "${VNET_NAME}-to-${VNET_B_NAME}" --vnet-name "$VNET_NAME" \
  --remote-vnet "$VNET_B_ID" --allow-vnet-access
az network vnet peering create -g "$RG_B" -n "${VNET_B_NAME}-to-${VNET_NAME}" --vnet-name "$VNET_B_NAME" \
  --remote-vnet "$VNET_ID" --allow-vnet-access

az network vnet peering list -g "$RG" --vnet-name "$VNET_NAME" \
  --query "[?contains(name,'${VNET_B_NAME}')].{name:name,state:peeringState,sync:peeringSyncLevel}" -o table
az network vnet peering list -g "$RG_B" --vnet-name "$VNET_B_NAME" \
  --query "[].{name:name,state:peeringState,sync:peeringSyncLevel}" -o table
```

### B4. Let VNET B resolve the database
```bash
PG_DNS_ZONE_ID=$(az postgres flexible-server show -g "$RG" -n "$PG_NAME" --query network.privateDnsZoneArmResourceId -o tsv)
PG_DNS_ZONE="${PG_DNS_ZONE_ID##*/}"
az network private-dns link vnet create -g "$RG" -z "$PG_DNS_ZONE" -n "${VNET_B_NAME}-link" \
  -v "$VNET_B_ID" --registration-enabled false
az network private-dns link vnet list -g "$RG" -z "$PG_DNS_ZONE" \
  --query "[].{name:name,state:virtualNetworkLinkState,vnet:virtualNetwork.id}" -o table   # both links Completed
```

### B5. The read replica and the writer endpoint
The primary must be `Ready` (not stopped). Run this step in the shell of B4 (`SNET_PG_B_ID`, `PG_DNS_ZONE_ID` and `PG_DNS_ZONE` are set there and in B2). The replica copies the whole database, which takes minutes to hours (about ten minutes for a small database). Meanwhile the primary shows an "updating" state, which blocks management operations but not connections.
```bash
PG_ID=$(az postgres flexible-server show -g "$RG" -n "$PG_NAME" --query id -o tsv)
az postgres flexible-server replica create -g "$RG_B" --replica-name "$PG_REPLICA_NAME" \
  --source-server "$PG_ID" -l "$LOCATION_B" --subnet "$SNET_PG_B_ID" \
  --private-dns-zone "$PG_DNS_ZONE_ID" --yes

az postgres flexible-server replica list -g "$RG" -n "$PG_NAME" -o table   # the replica listed
az postgres flexible-server show -g "$RG_B" -n "$PG_REPLICA_NAME" \
  --query "{state:state,role:replicationRole,tier:sku.tier,sku:sku.name,storageGb:storage.storageSizeGb,autogrow:storage.autoGrow,ha:highAvailability.mode}" -o json
```

Then add the virtual endpoints, with the replica as the member, and read the writer name:
```bash
az postgres flexible-server virtual-endpoint create -g "$RG" --server-name "$PG_NAME" -n "$PG_VE_NAME" \
  --endpoint-type ReadWrite --members "$PG_REPLICA_NAME"
az postgres flexible-server virtual-endpoint show -g "$RG" --server-name "$PG_NAME" -n "$PG_VE_NAME" -o json
PG_WRITER_HOST=$(az postgres flexible-server virtual-endpoint show -g "$RG" --server-name "$PG_NAME" -n "$PG_VE_NAME" \
  --query "virtualEndpoints[?contains(@,'writer')] | [0]" -o tsv)
echo "$PG_WRITER_HOST"
az network private-dns record-set list -g "$RG" -z "$PG_DNS_ZONE" -o table   # one A record per server: the primary's address and the replica's, in VNET B's Postgres subnet
nslookup "$PG_WRITER_HOST" | grep -i canonical   # aliases that end in <id>.<primary server>.private.postgres.database.azure.com
```
Save `PG_WRITER_HOST` in `env.sh`. The endpoint names are aliases in Azure's public DNS, not records in the private zone. They lead (the writer name, the public name of the primary, then `<id>.<server>.private.postgres.database.azure.com`) into the zone, which holds one A record per server.

**Monitoring.** 
```bash
PG_REPLICA_ID=$(az postgres flexible-server show -g "$RG_B" -n "$PG_REPLICA_NAME" --query id -o tsv)
PG_MAX_CONN_B=$(az postgres flexible-server parameter show -g "$RG_B" -s "$PG_REPLICA_NAME" -n max_connections --query value -o tsv)

metric_alert "${PG_REPLICA_NAME}-lag"         "$PG_REPLICA_ID" "avg physical_replication_delay_in_seconds > 300" 2 "The read replica is more than 5 minutes behind: a forced promotion would lose that much"
metric_alert "${PG_REPLICA_NAME}-down"        "$PG_REPLICA_ID" "max is_db_alive < 1"                           2 "The read replica does not answer"
metric_alert "${PG_REPLICA_NAME}-cpu"         "$PG_REPLICA_ID" "avg cpu_percent > 90"                          2 "Replica CPU above 90% for 5 minutes"
metric_alert "${PG_REPLICA_NAME}-memory"      "$PG_REPLICA_ID" "avg memory_percent > 90"                       2 "Replica memory above 90% for 5 minutes"
metric_alert "${PG_REPLICA_NAME}-storage"     "$PG_REPLICA_ID" "avg storage_percent > 90"                      2 "Replica storage above 90%: a full disk stops replication"
metric_alert "${PG_REPLICA_NAME}-connections" "$PG_REPLICA_ID" "avg active_connections > $((PG_MAX_CONN_B * 80 / 100))" 2 "Replica connections above 80% of max_connections"
metric_alert "${PG_REPLICA_NAME}-conn-failed" "$PG_REPLICA_ID" "total connections_failed > 5"                  3 "Failed connections to the replica"
metric_alert "${PG_NAME}-storage-replica"     "$PG_ID"         "avg storage_percent > 80"                      2 "The primary's storage is above 80% while a replica exists: a lagging replica makes it keep write-ahead log"
```
After a switchover or promotion the two servers swap roles, and a rule keeps the scope it was created with. The lag rule then belongs on the new replica, and the primary rules from step 2 on the new primary. Repeat the commands with the new scope, or create the full set on both servers from the start. Not run: the replica alerts firing for their real condition.

### B6. Container Apps environment B and its DNS
```bash
LAW_CUSTOMER_ID=$(az monitor log-analytics workspace show -g "$RG" -n "$LAW_NAME" --query customerId -o tsv)
LAW_KEY=$(az monitor log-analytics workspace get-shared-keys -g "$RG" -n "$LAW_NAME" --query primarySharedKey -o tsv)
az containerapp env create -g "$RG_B" -n "$ACA_ENV_B" -l "$LOCATION_B" \
  --infrastructure-subnet-resource-id "$SNET_ACA_B_ID" --internal-only true \
  --zone-redundant --logs-destination log-analytics \
  --logs-workspace-id "$LAW_CUSTOMER_ID" --logs-workspace-key "$LAW_KEY"
ACA_ENV_B_DOMAIN=$(az containerapp env show -g "$RG_B" -n "$ACA_ENV_B" --query properties.defaultDomain -o tsv)
ACA_ENV_B_STATIC_IP=$(az containerapp env show -g "$RG_B" -n "$ACA_ENV_B" --query properties.staticIp -o tsv)
APP_FQDN_B="${APP_NAME}.${ACA_ENV_B_DOMAIN}"

az network private-dns zone create -g "$RG_B" -n "$ACA_ENV_B_DOMAIN"
az network private-dns record-set a add-record -g "$RG_B" -z "$ACA_ENV_B_DOMAIN" -n "*" -a "$ACA_ENV_B_STATIC_IP"
az network private-dns record-set a add-record -g "$RG_B" -z "$ACA_ENV_B_DOMAIN" -n "@" -a "$ACA_ENV_B_STATIC_IP"
az network private-dns link vnet create -g "$RG_B" -z "$ACA_ENV_B_DOMAIN" -n "${VNET_NAME}-link" \
  -v "$VNET_ID" --registration-enabled false

az containerapp env show -g "$RG_B" -n "$ACA_ENV_B" \
  --query "{state:properties.provisioningState,zoneRedundant:properties.zoneRedundant,internal:properties.vnetConfiguration.internal,staticIp:properties.staticIp,domain:properties.defaultDomain}" -o json
az network private-dns link vnet list -g "$RG_B" -z "$ACA_ENV_B_DOMAIN" \
  --query "[].{name:name,state:virtualNetworkLinkState,vnet:virtualNetwork.id}" -o table
az network private-dns record-set a list -g "$RG_B" -z "$ACA_ENV_B_DOMAIN" \
  --query "[].{name:name,ip:aRecords[0].ipv4Address}" -o table
```

### B7. Gateway configuration: follow the writer endpoint
Render as in step 10, in the same shell, with the writer endpoint as the database host (this sets `GATEWAY_YAML_B64` for B8). `listen.trusted_proxies` needs no change: the ingress proxy of region B runs in the same platform-reserved range as that of region A (step 10, "Why the replicas, scaling and probes").
```bash
PG_HOST="$PG_WRITER_HOST"
export GW_FQDN TENANT_ID ENTRA_CLIENT_ID PG_HOST GROUP_DEVS_ID GROUP_RESTRICTED_ID GROUP_ADMINS_ID
scripts/render.sh gateway/gateway.yaml.tmpl gateway/gateway.yaml
GATEWAY_YAML_B64=$(base64 < gateway/gateway.yaml | tr -d '\n')
```
Apply the same config to the app of region A, so that it follows the writer endpoint too:
```bash
az containerapp secret set -g "$RG" -n "$APP_NAME" --secrets "gateway-yaml-b64=${GATEWAY_YAML_B64}"
REV_A=$(az containerapp revision list -g "$RG" -n "$APP_NAME" --query "[?properties.active].name | [0]" -o tsv)
az containerapp revision restart -g "$RG" -n "$APP_NAME" --revision "$REV_A"
az containerapp revision list -g "$RG" -n "$APP_NAME" --query "[].{name:name,health:properties.healthState,replicas:properties.replicas}" -o table   # Healthy, 3 replicas (4 for a minute while the old ones drain)
az containerapp logs show -g "$RG" -n "$APP_NAME" --tail 40 --format text   # "claude gateway listening", no database errors (a "Kubernetes error ... Closing the connection" line only means the stream followed a replica that stopped)
```
*Why:*
- **The trusted proxies stay as they are:** the gateway trusts `X-Forwarded-For` only from listed TCP peers. In B the peer is the ingress proxy of B, in the platform-reserved range (`100.100.0.0/17`) that is the same in every environment and region. One list and one rendered config serve both regions.
- **The writer endpoint in both environments:** if A kept the original server name in `store.postgres_url`, a switchover would leave it on a read-only replica, and sign-ins would fail while B worked. The hostname, `public_url` and the certificate stay.
- **Every later render must use the writer name too:** the lookup in step 7 sets `PG_HOST` to the original server name, so re-run `PG_HOST="$PG_WRITER_HOST"` before any render from here on (step 10, "To change the config later").

### B8. The app in region B
Run it in the shell of B7. In a new shell, first repeat the lookups from step 7 (`UAMI_ID`, `UAMI_CLIENT_ID`, `ACR_LOGIN_SERVER`, `PG_HOST`, `KV_URI`), set `PG_HOST="$PG_WRITER_HOST"` and repeat the render of B7.
```bash
az containerapp create -g "$RG_B" -n "$APP_NAME" --environment "$ACA_ENV_B" \
  --image "${ACR_LOGIN_SERVER}/${IMAGE_NAME}:${IMAGE_TAG}" \
  --user-assigned "$UAMI_ID" --registry-server "$ACR_LOGIN_SERVER" --registry-identity "$UAMI_ID" \
  --ingress external --target-port 8080 --allow-insecure false \
  --min-replicas 3 --max-replicas 6 --cpu 1.0 --memory 2Gi \
  --scale-rule-name cpu --scale-rule-type cpu --scale-rule-metadata type=Utilization value=70 \
  --termination-grace-period 150 \
  --secrets "gateway-yaml-b64=${GATEWAY_YAML_B64}" \
            "oidc-client-secret=keyvaultref:${KV_URI}secrets/oidc-client-secret,identityref:${UAMI_ID}" \
            "session-jwt-secret=keyvaultref:${KV_URI}secrets/session-jwt-secret,identityref:${UAMI_ID}" \
            "pg-password=keyvaultref:${KV_URI}secrets/pg-password,identityref:${UAMI_ID}" \
            "admin-write-key=keyvaultref:${KV_URI}secrets/admin-write-key,identityref:${UAMI_ID}" \
  --env-vars "GATEWAY_YAML_B64=secretref:gateway-yaml-b64" "OIDC_CLIENT_SECRET=secretref:oidc-client-secret" \
             "SESSION_JWT_SECRET=secretref:session-jwt-secret" "PG_PASSWORD=secretref:pg-password" \
             "ADMIN_WRITE_KEY=secretref:admin-write-key" "AZURE_CLIENT_ID=${UAMI_CLIENT_ID}" \
             "CLAUDE_CONFIG_DIR=/tmp/.claude" "CLAUDE_GATEWAY_DRAIN_TIMEOUT_MS=120000"

az containerapp show -g "$RG_B" -n "$APP_NAME" --query properties.configuration.ingress.fqdn -o tsv   # must equal $APP_FQDN_B

# Probes, as in step 10: export the app, insert gateway/probes.yaml under the container, apply
az containerapp show -g "$RG_B" -n "$APP_NAME" -o yaml \
  | perl -pe 'BEGIN { local $/; open F, "<", "gateway/probes.yaml" or die; $p = <F>; } $_ .= $p if $_ eq "      name: $ENV{APP_NAME}\n"' \
  > gateway/app-b.yaml
az containerapp update -g "$RG_B" -n "$APP_NAME" --yaml gateway/app-b.yaml

az containerapp revision list -g "$RG_B" -n "$APP_NAME" --query "[].{name:name,active:properties.active,health:properties.healthState,replicas:properties.replicas}" -o table   # Healthy, 3 replicas
az containerapp logs show -g "$RG_B" -n "$APP_NAME" --tail 40 --format text   # "claude gateway listening"
```

**Monitoring.**
```bash
APP_ID_B=$(az containerapp show -g "$RG_B" -n "$APP_NAME" --query id -o tsv)
metric_alert "${APP_NAME}-b-no-replica" "$APP_ID_B" "max Replicas < 1"                                    1 "Region B's container app has no running replica"
metric_alert "${APP_NAME}-b-restarts"   "$APP_ID_B" "max RestartCount > 3"                                2 "A replica in region B restarted more than 3 times"
metric_alert "${APP_NAME}-b-5xx"        "$APP_ID_B" "total Requests > 10 where StatusCodeCategory includes 5xx" 2 "Region B's container app returns 5xx responses"
metric_alert "${APP_NAME}-b-cpu"        "$APP_ID_B" "avg CpuPercentage > 80"                              2 "Region B replica CPU above 80% of its limit"
metric_alert "${APP_NAME}-b-memory"     "$APP_ID_B" "avg MemoryPercentage > 80"                           2 "Region B replica memory above 80% of its limit"
```

### B9. Register B in the Application Gateway
```bash
az network application-gateway address-pool update -g "$AGW_RG" --gateway-name "$AGW_NAME" \
  -n "$AGW_POOL" --servers "$APP_FQDN" "$APP_FQDN_B"
az network application-gateway show-backend-health -g "$AGW_RG" -n "$AGW_NAME" \
  --query "backendAddressPools[].backendHttpSettingsCollection[].servers[].{address:address,health:health,log:healthProbeLog}" -o json   # both members Healthy
```

### Runbook: fail over the database
Use this when the primary or its region is down and the gateway still runs (the case that the replica covers). Azure does not do this by itself. Nobody edits the gateway configuration or redeploys an app: every environment connects through the writer virtual endpoint, which repoints to the promoted server (except after a standalone promotion, at the end of this section).

1. **Confirm the outage** in Azure Service Health and with `az postgres flexible-server show -g "$RG" -n "$PG_NAME"`. Do not promote on a blip. The replica loses whatever it had not received.
2. **Promote the replica** (a forced promotion, the only mode that works while the primary is down):
   ```bash
   az postgres flexible-server replica promote -g "$RG_B" -n "$PG_REPLICA_NAME" \
     --promote-mode switchover --promote-option forced --yes
   az postgres flexible-server show -g "$RG_B" -n "$PG_REPLICA_NAME" --query "{state:state,role:replicationRole,ha:highAvailability.mode}" -o json
   ```
3. **Enable HA on the promoted server (required, manual).** A promotion leaves it without HA (replicas cannot have it) and Azure does not turn it on, so a zone failure takes the database down until you run this. It takes about ten minutes and does not affect the gateway: `az postgres flexible-server update -g "$RG_B" -n "$PG_REPLICA_NAME" --high-availability ZoneRedundant`. Re-check what a replica does not inherit, such as changed server parameters and PgBouncer.
4. **Check the gateway:** the backend health is `Healthy` again (`show-backend-health`, as in B9) and a `claude` sign-in works. Replicas that do not reconnect after the name repoints need `az containerapp revision restart`. To see which server the writer endpoint belongs to, run `az postgres flexible-server virtual-endpoint show -g "$RG_B" --server-name "$PG_REPLICA_NAME" -n "$PG_VE_NAME"` against the current primary. Against any other server, it fails with `VirtualEndpointOwnedByPrimaryServer`. `$PG_WRITER_HOST` does not change.
5. **Fail back** once the old region is healthy. The old primary rejoins as a replica by itself (virtual endpoints; seen after a planned switchover, not after a forced promotion). Wait until it has caught up. Then promote it with a planned switchover (`--promote-mode switchover --promote-option planned`, from the resource group of the original server) and enable HA by hand again (it is off on both servers after the swap). If it does not rejoin, delete it and create a new replica from the current primary as in B5.

If you promoted the replica to a standalone server instead (`--promote-mode standalone`), it keeps its own name and the writer endpoint no longer follows it. Set `store.postgres_url` to the new name in every environment (step 10, "To change the config later").

