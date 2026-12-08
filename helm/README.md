# KomMonitor Helm Chart

Deploys the [KomMonitor](https://www.kommonitor.de) platform on Kubernetes:
data management, Keycloak, importer, processing engine & scheduler, spatial
data processor, web client, the Prefect processes API (server + worker),
client configuration, an nginx request router and Redis (HA).

The chart ships **no database**. You bring a PostGIS-enabled PostgreSQL and
wire it through [`database`](#bring-your-own-database).

## Requirements

| Requirement            | Notes                                                                      |
| ---------------------- | -------------------------------------------------------------------------- |
| Kubernetes ≥ 1.25      | Tested against recent clusters; standard `apps/v1`, `batch/v1`, `networking.k8s.io/v1`. |
| Helm ≥ 3.8             | Runs `helm dependency update` to pull the public `redis-ha` subchart.      |
| PostGIS PostgreSQL     | See [Bring your own database](#bring-your-own-database).                   |
| Storage                | Four PVCs default to `ReadWriteMany` (client-config, processing-engine, spatial-data-processor, Prefect results). Use an RWX-capable StorageClass, or set `persistence.accessMode: ReadWriteOnce`. |
| Ingress controller     | Any class (`ingress.className`). Optionally cert-manager for TLS.          |
| Public images          | KomMonitor images are pulled from Docker Hub (`kommonitor/*`). Override any via `image.*`. |

## Install

```bash
# 1. fetch the public redis-ha subchart
helm dependency update ./helm

# 2. create a values file (externalUrl is the only mandatory setting)
cat > my-values.yaml <<'EOF'
externalUrl: https://kommonitor.example.com
database:
  host: my-postgres.example.com
  port: 5432
  dataManagement: { existingSecret: kommonitor-db-datamgmt }
  keycloak:       { existingSecret: kommonitor-db-keycloak }
  prefect:        { existingSecret: kommonitor-db-prefect }
ingress:
  className: nginx
  certManager:
    enabled: true
    clusterIssuer: letsencrypt-prod
EOF

# 3. deploy into its own namespace
helm upgrade --install kommonitor ./helm \
  --namespace kommonitor --create-namespace \
  -f my-values.yaml
```

> The release name is significant: Redis is reached as
> `<release>-redis-ha`. The examples above assume the release name
> `kommonitor`.

## Bring your own database

Create a PostgreSQL with PostGIS and **three databases** — one each for data
management (with the `postgis` extension), Keycloak and Prefect — plus a
login/role per database. Then create one Kubernetes `Secret` per service that
holds the username/password the pod reads via `secretKeyRef`:

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: kommonitor-db-datamgmt
type: Opaque
stringData:
  username: kommonitor
  password: "<strong-password>"
```

Repeat for `kommonitor-db-keycloak` and `kommonitor-db-prefect`, and point
`database.<service>.existingSecret` at them. If your secrets use different
key names, set `database.<service>.usernameKey` / `.passwordKey`. The default
values follow Zalando Postgres-Operator secret naming — override them unless
you run that operator.

## Key values

| Value                                       | Default                      | Purpose                                                  |
| ------------------------------------------- | ---------------------------- | -------------------------------------------------------- |
| `externalUrl`                               | `https://kommonitor.example.com` | Public base URL; drives Keycloak, API routes, CORS, Swagger and the imported realm. Must be `scheme://host`; a trailing slash is stripped. |
| `keycloakRealm`                             | `kommonitor`                 | Realm name (also used in the pre-baked realm import).    |
| `database.host` / `database.port`           | `postgres-server` / `5432`   | Reachable host/port of your PostgreSQL.                  |
| `database.<svc>.existingSecret`             | operator-style names         | Secret with the DB credentials for each service.         |
| `image.<component>.repository` / `.tag`      | Docker Hub `kommonitor/*`    | Per-component image.                                     |
| `persistence.storageClass`                  | `""` (cluster default)       | StorageClass for the four PVCs.                          |
| `persistence.accessMode`                    | `ReadWriteMany`              | Access mode for the four PVCs.                           |
| `ingress.enabled` / `.className` / `.tlsSecret` | `true` / `nginx` / `kommonitor-tls` | Ingress for the nginx router.                          |
| `ingress.certManager.clusterIssuer`         | `""`                         | When set, adds the cert-manager `cluster-issuer` annotation. |
| `geocoderUrl` / `orsUrl`                    | public HS-Bochum demo        | Third-party Geocoder / Open-Route-Service — replace for production. |
| `metrics.serviceMonitor.enabled`            | `true`                       | Keycloak `ServiceMonitor`; only rendered when the Prometheus-Operator CRD `monitoring.coreos.com/v1` exists. |
| `encryptionPassword`                        | `password`                   | Shared secret for optional data encryption; change if `ENCRYPTION_ENABLED` is turned on. |

## Notes

- **Bootstrap jobs.** `templates/keycloak/{bootstrap-admin,service-secrets}.job`
  (PreSync) generate random admin/client/bot credentials into Secrets if absent;
  `provision-bot-users` (PostSync) converges the bots and confidential-client
  secrets into Keycloak. The `argocd.argoproj.io/*` annotations are inert
  outside Argo CD — with plain `helm install` the jobs simply run as normal
  `batch/v1` Jobs. A Job's pod template is immutable, so a plain
  `helm upgrade` that changes a Job (e.g. a new `image.kubectl` or
  `image.debugTools` tag) fails with `field is immutable`; delete the Jobs
  first (`kubectl -n <ns> delete job -l app.kubernetes.io/instance=<release>`)
  and re-run the upgrade. Argo CD recreates hook Jobs on its own.
- **Realm import is first-run only.** Keycloak imports
  `files/keycloak-realm-kommonitor.json` (client URLs templated from
  `externalUrl`) only when the realm does not yet exist. Later console changes
  are kept.
- **Prefect server must not be scaled** (`replicas: 1`): multiple replicas would
  run Alembic migrations concurrently.
- **Geocoder / ORS** default to the public demonstration instances; run your own
  for production workloads.

## Uninstall

```bash
helm uninstall kommonitor --namespace kommonitor
```

The `redis-ha` subchart and the four PVCs are removed with the release; your
external PostgreSQL is untouched.
