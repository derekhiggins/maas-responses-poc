# MaaS -> Proxy field sketch: Responses (3.7)

**Start with [the tested tenant Proxy](MAAS-TARGET.md)** and its paired input/output.
It uses the draft #2009 fields, a shared Chat/Responses chain and ai v0.15.1.
For the proposed grid image, bind Postgres client certificates using mounted files,
not `PGPASSWORD`. The Secret namespace and identity contract still need agreement.

## Earlier design exploration (historical, pre-#2009)

The notes below retain the alternatives and open questions for optional tools.
They predate file mounting, `spec.clusters` and the grid binary. In #2009 web search
is on `MaasTenantConfig.spec.responses.webSearch` (`provider`, `credentialSecretRef`);
MCP and compaction have no proposed CRD fields in that PR.

Based on the POC
([README.md](README.md), `40-proxy-agentic.yaml`, `41-proxy-trusted.yaml`), gateway-controller
`main` (`157c4ac`), praxis-proxy/ai `origin/main` and the MaaS 3.6
[guardrails-responses design](https://github.com/opendatahub-io/models-as-a-service/tree/main/docs/content/architecture-internals/proposals/guardrails-responses).

Fields marked **new** don't exist in models-as-a-service `main`.

## Assumptions

- **Writer:** ai-gateway-controller (AIGC) reconciles `AITenant` and writes the Proxy. This
  follows the 3.6 design, which moves AITenant reconciliation and generated Praxis resources
  to AIGC, and the 3.7 plan to merge gateway-controller into AIGC (AIGC #277 starts the
  monorepo; gateway-controller #132 adds `AddToManager` for embedding). RHAIGW-645 requires
  "MaaS-generated Proxy/Policy configuration", but nobody has started the generator and no
  Jira item tracks it (RHAIGW-648 is the Proxy controller itself).
- **Topology:** standalone Praxis behind Envoy (daisy chain), not ExtProc. Auth stays in
  Kuadrant -> maas-api; Praxis trusts the identity headers it injects.
- **Field placement:** the `AITenant.spec.responses` shape from #1668 (reverted in #1712),
  plus new tool sub-fields. Per-model adapter mode goes on `MaaSModelRef`, as in the 3.6
  design.

## MaaS input

```yaml
kind: AITenant                       # maas.opendatahub.io/v1alpha1
spec:
  responses:                         # new (#1668 shape)
    enabled: true                    # Responses + Conversations together
    storage:
      mode: PlatformDefault          # -> platform store Secret (below)
      deletionPolicy: Retain
    retention:
      maxAge: 168h
    compaction:                      # new
      modelRef: {name: granite-7b, namespace: models}   # MaaSModelRef used as summarizer
    webSearch:                       # new
      provider: brave                # brave | tavily
      credentialRef: {name: web-search, key: api-key}
    mcp:                             # new
      connectors:
        - id: weather
          url: http://weather-mcp.tools.svc:8000/mcp
          toolPolicy: AllowAll       # Deny (default) | ReadOnly | AllowAll
---
kind: MaaSModelRef
spec:
  capabilities:                      # new (3.6 design)
    responses:
      mode: ChatCompletions          # default | Native | Unsupported
```

## Field -> Proxy mapping

| MaaS field | Proxy output |
|---|---|
| `responses.enabled` | Adds the Responses chain: `ai_operation`, `openai_responses_request`, `openai_tool_parse`, `state_owner`, `openai_conversations`, `openai_responses_store`, `openai_responses_rehydrate`, then `iterative_request_router` with `openai_stream_events` + `openai_agentic_loop` in the step. When omitted, no Responses filters are rendered and the Responses/Conversations routes are rejected |
| `responses.storage` | Store Secret rendered into both `openai_conversations` and `openai_responses_store` (see Store), plus `secretEnv` `PGPASSWORD` and the CA in `files` |
| `responses.retention.maxAge` | `ttl` on both store filters (Praxis `main` has `ttl` / `sweep_interval` / `sweep_batch_size`). Semantics still need checking against the design's retention contract |
| `responses.compaction.modelRef` | `openai_responses_compact` with `inference_url` = resolved model Service + `/v1/chat/completions`, `default_model` = served model name, `allow_private_inference_url: true`. The callout is anonymous, so it skips MaaS auth and quota and an ExternalModel summarizer (needs credentials) won't work |
| `responses.webSearch` | `openai_web_search_dispatch` in the IRR step: `provider`, `api_key.env_var: WEB_SEARCH_API_KEY` plus a `secretEnv` entry. With `api_key.file` after #93 |
| `responses.mcp.connectors[]` | `openai_mcp_connector` in the IRR step: `require_connector: true`, `connectors[]` (`id`, `server_url`, `tool_policy`). Also sets `insecureOptions.allowPrivateUpstreams: true` if any connector is in-cluster |
| `MaaSModelRef` (and backend `LLMInferenceService` / `ExternalModel`) | One `load_balancer` cluster per model (endpoint, `trusted_private_endpoints`), plus a `router` route keyed on model |
| `capabilities.responses.mode` | `ChatCompletions`: cluster `application_protocol: openai_chat_completions` (`openai_responses_to_chat_completions` + `path_rewrite` fire). `Native`: `openai_responses`, so `openai_responses_proxy` fires. `Unsupported`: the generator adds a rejecting `/v1/responses` route for the model, conditioned on `x-praxis-ai-model` (the catch-all route would otherwise bind it) |
| Tenant / guardrails | Out of scope here. The 3.6 design's `ai_guardrails` entries go into the same chain; NeMo token/CA need #93 |

Typed Proxy fields used: `image`, `replicas`, `listeners`, `service`, `secretEnv`,
`insecureOptions`, `filterChains[].filters[].{name,conditions,inlineFilter.type}`,
`inlineFilter.files`. Everything else is in `inlineFilter.config`.

## Store config

One Secret with the backend type, URL and credentials. The generator renders it into both
store filters, so admins don't set it twice. Praxis already shares one backend between
filters with matching config (`apis/src/store/plan.rs`), so the duplication only exists in
the rendered config.

```yaml
kind: Secret
metadata: {name: responses-db-config}   # platform binding (3.6 design name)
stringData:
  backend: postgres                     # postgres | sqlite (dev only)
  url: postgres://praxis@db.example:5432/responses   # no password
  password: ...                         # -> secretEnv PGPASSWORD
  sslMode: verify-full                  # optional, Praxis default verify-full
  ca.crt: ...                           # -> files, ssl_root_cert (after #93)
  # optional cert auth: tls.crt / tls.key -> ssl_client_cert / ssl_client_key
```

Rendered, for each of the two store filters:

```yaml
- name: store
  inlineFilter:
    type: openai_responses_store
    files:                                # after #93; both filters share one projection
      - name: db-ca
        secretRef: {name: responses-db-config, key: ca.crt}
    config:
      backend: postgres
      database_url: postgres://praxis@db.example:5432/responses
      ssl_mode: verify-full
      ssl_root_cert: praxis://files/db-ca
      allow_private_database_url: true    # required for any DNS name, see Private network
      ttl: 168h
      responses_table: openai_responses
      conversations_table: openai_conversations
```

Things to note:
- The 3.6 design proposes `responses-db-config` / `DB_CONNECTION_URL` (a full URL) plus a
  separate `responses-db-ca`. Praxis `database_url` is a plain string: it can't be read
  from an env var or file, and an embedded password would end up in the ConfigMap. So the
  password is split into its own key and passed as `PGPASSWORD` (works, POC phase 3). The
  alternative is asking Praxis to support `database_url` from an env var or file, which
  keeps `DB_CONNECTION_URL` as is.
- The generator reads the non-secret keys (`backend`, `url`, `sslMode`) from the Secret and
  writes them into the rendered ConfigMap. The URL holds host, user and db, but no password.
- Postgres TLS needs #93. `filterChains[].filters[].inlineFilter.files` and
  `praxis://files/<name>` parsing are on `main` (#118, #126). The reconciler doesn't mount
  or substitute them yet (`parseFileURI` has no callers). Until then: `ssl_mode: disable`
  or `require`, which only works if the DB allows it.
- `secretEnv` and `files` are same-namespace only. The platform Secret lives in the infra
  namespace, so it has to be copied into the Proxy namespace or the Proxy has to live there
  (open question 2).
- The future `storage.mode: ExternalPostgres` / `connectionSecretRef` uses the same Secret
  shape.

## Secrets: secretEnv vs files

| Secret | Now | After #93 |
|---|---|---|
| Postgres password | `secretEnv` `PGPASSWORD` | Same, or switch to cert auth |
| Postgres CA / client cert+key | Not possible | `files`, set as `ssl_root_cert` / `ssl_client_cert` / `ssl_client_key` (key must be mode 0600, so check the #93 projection mode, which is 0644) |
| Web search API key | `secretEnv` (`api_key.env_var`) | `files` (`api_key.file`, watched for rotation) |
| NeMo token / CA | Not possible | `files` (`provider.token_file`, CA) |
| ExternalModel provider credentials | AIGC mounts them as files today | `files` (needed for #94 parity, not specific to Responses) |
| MCP credentials | None in config. Per-user values come via `callout_credentials` slots from headers the auth boundary sets (`user_credential`, `authorization_assertion`) | Same |

Changes to `secretEnv` roll the pods. Reload behaviour for `files` is still being designed
in #93.

## Private-network opt-ins

| Opt-in | Scope | Needed for | MaaS sets |
|---|---|---|---|
| `insecureOptions.allowPrivateEndpoints` | Global, IP-literal upstreams | IP endpoints | No, if clusters use Service DNS names. The POC kept it on; dropping it is untested |
| `insecureOptions.allowPrivateUpstreams` (#114) | Global, every upstream hostname and callout | In-cluster MCP, Files (`openai_file_resolve`), NeMo callouts (these only honour the global flag) | Only when an in-cluster MCP connector, Files or NeMo is configured |
| `load_balancer` `clusters[].trusted_private_endpoints` | Per host, RFC 1918 / ULA only | Model Service hostnames (inference, IRR step) | Always, one per model host (`41-proxy-trusted.yaml`) |
| `allow_private_database_url` | Per store filter | Any `database_url` with a DNS name or private address | Always: the default rejects all DNS names, not just private ones |
| `allow_private_inference_url` | Compact filter | In-cluster summarizer | When compaction is set |
| Web search `base_url` | None | Public provider | Nothing. Runtime bug: an in-cluster `base_url` works without the global flag ([issues-praxis-ai-runtime.md](issues-praxis-ai-runtime.md)) |

`allowPrivateUpstreams` is the only broad switch, and MCP has no per-host alternative. MaaS
should only set it when an in-cluster MCP connector is configured, which only a platform
admin can do (on AITenant).

## Image

- Responses filters only exist in `ghcr.io/praxis-proxy/ai:<ver>-experimental` (the
  `full,openai-all,store-all` build). The plain `ai:<ver>` and the core `praxis` image
  don't have them.
- The controller runs `command: [praxis]`. The AI image only gets a `praxis` symlink with
  ai#2297 (merged 2026-12-03, not released; latest is v0.13.0). The POC uses a locally
  built image until then.
- `Proxy.spec.image` should come from operator/runtime config, not a MaaS CR field.
  `status.availableFilters` can confirm the image has the Responses filters.

## Opaque vs templated

The Proxy has typed fields only for top-level filter entries. IRR steps, branches, outbound
chains and nested `filter:` entries are all `inlineFilter.config`.

Fixed template (opaque, same for every tenant):
- Filter order and IRR step structure, `on_result` transitions, the 404/405
  `static_response` entries
- `openai_stream_events` / translator / IRR byte and time limits
- `openai_responses_request`, `openai_tool_parse`, `openai_responses_rehydrate`

Generated by MaaS (inside `inlineFilter.config`):
- Store settings in both store filters (URL, backend, TLS, `ttl`, private opt-in)
- `state_owner` trusted-header names (must match what the AuthPolicy injects)
- Model routes and clusters: endpoints, `application_protocol` per mode,
  `trusted_private_endpoints`, model rewrites
- Compaction `inference_url` / `default_model`, web search provider, MCP connectors
- `max_iterations` >= `max_infer_iters` + 1
- `praxis://files/<name>` references. Needs confirming that substitution reaches values
  nested inside IRR steps, with `files` declared on the IRR entry

Generated by MaaS (typed Proxy fields): `secretEnv`, `files`, `insecureOptions`, listener
and `image`.

## Open questions for Craig

1. **Writer:** is AIGC (with gateway-controller merged in) the component that writes the
   Proxy from `AITenant`, and who owns that work? Nobody has started it and RHAIGW-645 has
   no child item for it.
2. **Namespaces:** where does the tenant Proxy live, and how do Secrets from the infra
   namespace (DB) or `ai-tenants` (web search) reach it, given `secretEnv` / `files` are
   same-namespace only? Copy them in, or allow cross-namespace refs?
3. **Store Secret:** is it OK for the generator to copy non-secret Secret keys (backend,
   URL) into the rendered ConfigMap? Or should we ask Praxis to support `database_url` from
   an env var or file?
4. **Files / Vector Stores for 3.7:** do they get MaaS CRD fields (e.g. under
   `AITenant.spec.responses`, or new MaaS resources) or are they raw Proxy only? #65 / #66
   are `AIGateway.spec.inference` stanzas, i.e. 3.8. Should they be re-scoped to 3.8 with
   the 3.7 placement decided here? Batch-gateway keeps `/v1/files` in 3.7 (RHAI-57731),
   which limits native Praxis Files on batch-enabled gateways.
5. **#93 timing:** mounting is needed for Postgres TLS, NeMo token/CA and ExternalModel
   credentials (#94). Is it a 3.7 blocker? Will `praxis://files` resolve inside nested
   filter config?
6. **Opaque config:** is it acceptable for 3.7 that nearly all of the Responses pipeline is
   untyped `inlineFilter.config`, with validation coming only from Praxis at load time
   (#83)?
7. **MCP:** do connectors belong on AITenant, or come from MCP Gateway (#101), with Praxis
   using `broker_path` instead of per-server URLs?
8. **Trust boundary:** with Envoy daisy-chaining to Praxis, who makes sure only the gateway
   can reach the Proxy Service (NetworkPolicy) so `state_owner` trusted headers can't be
   spoofed?
9. **Storage changes:** filter chain edits hot-reload, so a changed store URL takes effect
   without a rollout. The 3.6 design requires an explicit migration. Should the generator
   fence this, or Core?
10. **Image:** will the product image ship the experimental feature set, and who sets
    `spec.image` (operator config vs MaaS)?

## Note: Praxis service registry

[enhancements#23](https://github.com/praxis-proxy/enhancements/pull/23) (praxis#1375,
milestone v0.9.0) proposes a top-level `services:` section for shared runtime resources
such as DB pools. If the stores move onto it (depends on 00099), both store filters could
reference one service instead of duplicating settings. That would need a Proxy field for
`services:` and a non-chain file root in #93. It's additive (no `services:` = today's
behaviour), so this sketch stays on per-filter store config.
