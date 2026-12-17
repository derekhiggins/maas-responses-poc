# Responses POC

OpenAI Responses and Conversations on Praxis, deployed with the gateway-controller
`Proxy` CRD on kind. Two Proxies share the `responses-poc` namespace and backends:

- `responses` ([20-proxy.yaml](20-proxy.yaml)) - the wider Responses feature set: storage,
  conversations, MCP, web search and compaction.
- `tenant` ([50-proxy-maas.yaml](50-proxy-maas.yaml)) - hand-written target for the AIGC
  generator: one MaaS tenant and one model, Chat and Responses on a shared chain.

## Requirements

- Image `ghcr.io/praxis-proxy/ai:0.15.1-experimental`. Only the `-experimental` build has
  the Responses filters; it also has the `praxis` binary name the controller runs.
- bash, openssl, curl with `--json`, jq, kubectl and podman or docker.
- gateway-controller `main` with
  [#169](https://github.com/praxis-proxy/gateway-controller/pull/169) (`spec.clusters`,
  used by `responses`); there is no release yet. From the root of a gateway-controller
  checkout, create a kind cluster with the controller built and deployed:

```console
git clone https://github.com/praxis-proxy/gateway-controller.git
cd gateway-controller
make kind-up KIND_CLUSTER_NAME=responses-poc
```

This uses the repo's `bin/kind` (v0.33.0); an older system `kind` fails with
`unknown containerd config version: 4`.

## Setup

Run these from this directory (the one containing this README):

```console
kubectl apply -f 00-namespace.yaml
kubectl -n responses-poc create secret generic postgres \
  --from-literal=password="$(openssl rand -hex 16)"
kubectl -n responses-poc create secret generic web-search --from-literal=api-key=poc-dummy-key
kubectl apply -f 10-backends.yaml -f 20-proxy.yaml -f 50-proxy-maas.yaml
kubectl -n responses-poc wait --for=condition=Ready proxy/responses proxy/tenant --timeout=180s
```

Start the port-forwards in the background, run the tests, then stop the port-forwards:

```console
kubectl -n responses-poc port-forward svc/tenant 18085:8080 >/dev/null &
kubectl -n responses-poc port-forward svc/responses 18084:8080 >/dev/null &
sleep 2
bash test-maas.sh
bash test-proxy.sh
kill %1 %2
```

Backends:
- `sim:8000` - llm-d-inference-sim v1.2.0, model `test-model`. Serves Chat Completions
  and `/v1/responses` natively.
- `postgres:5432` - Postgres 17 on a PVC, user/db `praxis`, password in Secret
  `postgres`. Proxies connect with `postgres://praxis@postgres:5432/praxis` and
  `PGPASSWORD` from `secretEnv`. Both Proxies use the same tables.
- `tools-mock:8000` - JSON-RPC MCP endpoint (`/mcp`, tool `get_weather`) and a fake Brave
  API (`/res/v1/web/search`), used by `responses`.

To discard everything, including Postgres data, delete the `responses-poc` namespace.

## Tenant Proxy (MaaS target)

[50-maas-input.yaml](50-maas-input.yaml) shows the proposed
[MaaS #2009](https://github.com/opendatahub-io/models-as-a-service/pull/2009) inputs (not
applied). [50-proxy-maas.yaml](50-proxy-maas.yaml) is the hand-written output. The
simulator stands in for a resolved model Service.

One tenant, listener and inference chain serve both APIs:

```text
state_owner -> ai_operation
  -> Responses request -> Conversations -> response store -> rehydrate
     (stored operations can return locally)
  -> iterative_request_router (POST)
     -> project identity to the trusted simulator
     -> only /v1/responses: stream events -> translate -> rewrite path
     -> shared router -> load_balancer -> sim:8000/v1/chat/completions
```

The key question for AIGC: can the tenant renderer provide the resolved model routes
and clusters separately from where it places the router and load balancer? In this
example they go inside the iterative request router (IRR) step. With Responses off,
the renderer can use its normal Chat path and omit the Responses filters and DB binding.

On ai v0.15.1, separate Chat and Responses chains on the same listener were validated
as one pipeline. Praxis rejected a top-level load balancer alongside the IRR and a
conditional `state_owner`. Core also requires the IRR to be last in its chain.
This example uses one working layout; multi-model routing is still open.

| Generator input | Output |
|---|---|
| `AITenant.spec.responses.enabled` | Add stateful Responses and Conversations before inference, and the adapter inside the IRR |
| `storage.mode: PlatformDefault` | Resolve one DB binding for both stores. `Retain` is a controller lifecycle rule, not a Praxis field |
| `retention.maxAge: 168h` | `ttl` on both stores; accepted by Praxis. Sweep timing and strict read expiry remain unverified |
| `MaaSModelRef.spec.capabilities.responses.mode: ChatCompletions` (default) | Translate and rewrite Responses only. Direct Chat uses the same destination |
| Resolved model endpoint | Router target and load balancer cluster with Service DNS and per-host trust |

`Native` would use passthrough; `Unsupported` must reject Responses for that model.
Neither mode is exercised here. Keep web search, MCP and compaction out of the baseline.

`test-maas.sh` verifies direct Chat, translated Responses, continuation, streamed
persistence, two-turn conversations and owner-only deletion. Missing subject returns
401. A different subject gets 404 on reads and deletion, and 400 on continuation.

The client supplies `x-poc-subject` to simulate a trusted boundary. Anyone reaching
this POC can choose a subject. MaaS must supply verified tenant UID, issuer and
subject, authorize local operations before they return, and keep internal identity
out of external provider requests. The POC projects test identity to the simulator only.

The POC uses password auth without TLS. The proposed grid binary needs client
certificates. Real policy enforcement, usage attribution, grid integration and
MaaS reconciliation remain separate integration work.

## Feature Proxy

`responses` passes Responses through to the sim (`openai_responses_proxy`) and adds:
- `openai_conversations`, `openai_responses_store` (both `backend: postgres`,
  `allow_private_database_url: true`, `ssl_mode: disable`) and `openai_responses_rehydrate`.
- `openai_responses_compact`, calling the top-level `summarizer` cluster from `spec.clusters`.
- An IRR loop through web search, the MCP connector and `openai_agentic_loop`. The sim
  emits a `function_call` whenever function tools are present and a message once a
  `function_call_output` follows, so one tool round then an answer. Web search uses
  `native_tool_compat: true` (the sim rejects hosted tool types).
- `insecureOptions.allowPrivateUpstreams` ([gateway-controller#114](https://github.com/praxis-proxy/gateway-controller/pull/114)) for the in-cluster
  MCP mock. Model upstreams use per-host `trusted_private_endpoints`.

`test-proxy.sh` verifies stored Responses, retrieval, continuation, streamed storage,
conversations, buffered and streamed MCP loops, web search, compaction and deletion.

Also verified manually:
- The controller adds `name` and `failure_mode: closed` to each top-level filter
- Streamed events gain `sequence_number`; a streamed tool loop composes one logical stream
- Store tables are created in Postgres on first use
- Deleting the Praxis pod keeps responses, conversations and continuation working
- `WEB_SEARCH_API_KEY` via `secretEnv` reaches the provider as `x-subscription-token`
- Pointing the `summarizer` cluster at a dead port makes compaction return 502
  ("summarization callout rejected"); restoring it returns 200, both by hot reload

## Findings

- Top-level clusters: ai v0.15 replaced the compact filter's `inference_url` with a
  required `cluster` naming a top-level cluster ([ai#2440](https://github.com/praxis-proxy/ai/pull/2440)). `http_callout`,
  `external_metering`, the MCP broker and the Files S3 store also need top-level clusters.
  Core renders typed `spec.clusters`
  ([gateway-controller#169](https://github.com/praxis-proxy/gateway-controller/pull/169)).
- Status: config errors only show at pod start. A new pod crash-looping on bad config left
  the Proxy `Programmed=True` and `Ready=False RollingOut "1/1 updated, 1/1 ready"` (the
  ready replica was the old pod).
- Private network opt-ins are inconsistent:
  - Upstream hostnames resolving to private IPs need the `load_balancer` cluster's
    `trusted_private_endpoints` (per host, RFC 1918 / unique-local only) or the global
    `insecureOptions.allowPrivateUpstreams`. `allowPrivateEndpoints` only covers IP
    literals.
  - MCP, Files (`openai_file_resolve`) and NeMo guardrails callouts only honour
    `allowPrivateUpstreams`; with only per-host trust, MCP fails with `SsrfBlocked`.
  - The stores reject any DNS name or private address in `database_url` unless
    `allow_private_database_url: true`, which `insecureOptions` doesn't cover.
- Postgres TLS: `ssl_mode` defaults to `verify-full`; `ssl_root_cert` and client certs are
  file paths. Core supports mounted filter files
  ([gateway-controller#137](https://github.com/praxis-proxy/gateway-controller/pull/137)); the POC uses `ssl_mode: disable`.
- The store connection settings (URL, TLS, private opt-in) are repeated in
  `openai_conversations` and `openai_responses_store`; a store Secret/ref rendered into
  both would remove the duplication.
- Rollout model: `computeStartupRevision` hashes listeners, admin, `insecureOptions`,
  image and `secretEnv`; changing any of them rolls the pods. Filter chain changes do not
  roll: the ConfigMap updates in place and Praxis hot-reloads after the kubelet volume
  sync (35-60s). `Ready` stays `True` meanwhile with the old config serving.
- `openai_responses_request` `on_invalid` covers only bodies that fail to parse
  (`{not json` gets a 400); schema-invalid JSON such as `{"input":42}` reaches the
  backend by design.
- Continuing from a response with status `incomplete` (e.g. truncated by
  `max_output_tokens`) returns 400.
- Runtime bugs:
  - The web search `base_url` callout reaches an in-cluster Service DNS name without
    `allow_private_upstreams`, although the ai source says it is gated by it.
  - MCP responses include the lowered `function_call` item (`poc__get_weather`) next to
    `mcp_call`, which hosted OpenAI does not.
