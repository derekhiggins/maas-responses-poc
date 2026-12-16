# Responses POC manifests

**For the AIGC generator, start with [the tenant Proxy example](MAAS-TARGET.md).**
It includes paired MaaS inputs and Core output, setup and assertions for shared
Chat and Responses routing. It uses its own `maas-target` namespace.

The earlier experiments below use `responses-poc`. See [../POC-PLAN.md](../POC-PLAN.md).

## Runtime image

All examples use `ghcr.io/praxis-proxy/ai:0.15.1-experimental`. This build includes
the Responses filters and the `praxis` symlink required by the controller.

Use the gateway-controller `bin/kind` (v0.33.0); an older system `kind` fails with
`unknown containerd config version: 4`.

## Controller

Both agentic examples need `spec.clusters`, available on gateway-controller
`main` since #169. Install the matching CRDs, then build and deploy to kind:

```console
make docker-build IMG=docker.io/library/gateway-controller:dev
podman save -o /var/tmp/gc-dev.tar docker.io/library/gateway-controller:dev
KIND_EXPERIMENTAL_PROVIDER=podman bin/kind load image-archive /var/tmp/gc-dev.tar --name gateway-controller-dev
make deploy IMG=gateway-controller:dev && git checkout config/manager/kustomization.yaml
kubectl -n gateway-controller-system rollout restart deploy/gateway-controller-controller-manager
```

## Backends (phase 1)

```console
kubectl apply -f 00-namespace.yaml
kubectl -n responses-poc create secret generic postgres \
  --from-literal=password="$(openssl rand -hex 16)"
kubectl apply -f 10-sim.yaml -f 11-postgres.yaml
```

- `sim:8000` - llm-d-inference-sim v1.2.0, model `test-model`, `--max-model-len=8192`.
  Serves `/v1/responses` natively (non-streaming, `stream: true`, multi-turn `input`
  arrays), so phase 2 uses `openai_responses_proxy` passthrough.
- `postgres:5432` - Postgres 17 on a PVC, user/db `praxis`, password in Secret
  `postgres` key `password`. Use `postgres://praxis@postgres:5432/praxis` with
  `PGPASSWORD` from `secretEnv`.

## Stateless Responses (phase 2)

```console
kubectl apply -f 20-proxy-stateless.yaml
```

All phases use simulator Service DNS with `trusted_private_endpoints`. Manifests
20, 30, 40 and 41 replace the same `responses` Proxy. After switching, check the
current generation's conditions and allow time for config reload before testing.

Verified:
- Proxy `Accepted`, `ResolvedRefs`, `Programmed`, `Ready`
- Rendered config matches `response-store.yaml` minus the store (controller adds `name`
  and `failure_mode: closed` to each top-level filter)
- `POST /v1/responses` non-streaming and `stream: true` return 200 via the `responses`
  Service; streamed events gain `sequence_number`
- `GET /v1/responses/{id}` returns 404 (no store)

## Stateful Responses + Conversations (phase 3)

```console
kubectl apply -f 30-proxy-stateful.yaml
kubectl -n responses-poc run t --rm -i --restart=Never --image=curlimages/curl \
  --command -- sh -s < test-stateful.sh
```

Adds `openai_conversations`, `openai_responses_store` (both `backend: postgres`,
`allow_private_database_url: true`, `ssl_mode: disable`) and `openai_responses_rehydrate`.
`database_url` has no password; `PGPASSWORD` comes from `secretEnv`.

Verified:
- Store honours `PGPASSWORD`; tables created in Postgres on first use
- `store` default true: `GET /v1/responses/{id}`, `GET .../input_items`, `DELETE` (then 404)
- `stream: true` responses are stored and retrievable
- `previous_response_id` prepends history (input tokens 10 -> 27)
- `POST /v1/conversations`, two responses with `conversation`, items list has all four items
- Deleting the Praxis pod keeps responses, conversations and continuation working
- Editing a filter field (IRR `timeout_ms`) does not roll the pod; hot reload after ~35s

## Agentic loop and compaction (phase 4)

```console
# 40-proxy-agentic.yaml sets insecureOptions.allowPrivateUpstreams (gateway-controller #114)
# and spec.clusters (see Controller).
kubectl apply -f 12-tools-mock.yaml
kubectl -n responses-poc create secret generic web-search --from-literal=api-key=poc-dummy-key
kubectl apply -f 40-proxy-agentic.yaml
kubectl -n responses-poc run t --rm -i --restart=Never --image=curlimages/curl \
  --command -- sh -s < test-agentic.sh
```

`tools-mock` serves a JSON-RPC MCP endpoint (`/mcp`, tool `get_weather`) and a fake Brave
API (`/res/v1/web/search`). The sim emits a `function_call` whenever function tools are
present and a message once a `function_call_output` follows, so one tool round then an
answer. Web search uses `native_tool_compat: true` (the sim rejects hosted tool types).

Verified:
- IRR loop: web search request runs iteration 0 (tool call) and 1 (answer); output has
  `web_search_call` + `message`
- Streaming loop composes one logical stream (one `response.completed`) and is stored
- `WEB_SEARCH_API_KEY` via `secretEnv` reaches the provider as `x-subscription-token`
- `POST /v1/responses/compact` with `previous_response_id` returns `response.compaction`
  (summarizer callout to the sim Chat Completions endpoint)
- On ai 0.15 (2026-12-14) compaction uses `cluster: summarizer`, a top-level cluster from
  `spec.clusters`. Pointing the cluster at a dead port returns 502 ("summarization callout
  rejected"); restoring it returns 200. Both edits hot reload on the same pod

- MCP loop (buffered and streaming): `mcp_list_tools`, `mcp_call` with the server
  output, then `message`; the response also exposes the lowered `function_call`
  (`poc__get_weather`), which hosted OpenAI does not
- With `allowPrivateUpstreams`, Service DNS names work for the IRR endpoint and MCP;
  without it, `trusted_private_endpoints` covers the IRR endpoint but not MCP (see Findings)
- Phase 3 checks still pass on this Proxy

### Per-host trust comparison

Apply `41-proxy-trusted.yaml` instead of 40 and run `test-agentic.sh` again.
Both examples use `spec.clusters[].endpoints[].address` and `trustedPrivateEndpoints`
for compaction. Only 40 enables `allowPrivateUpstreams` for the in-cluster MCP mock.
With 41, expect MCP to return 502, but web search and compaction to return 200.
Reapply 40 to restore MCP.

## Findings

- Runtime image: the controller sets `command: [praxis]`,
  `args: [--config, /etc/praxis/config/config.yaml]`, written for the core image
  (`ghcr.io/praxis-proxy/praxis`, used by e2e and samples). The AI image binary is
  `praxis-ai` and the Proxy API has no command override.
  - Args-only doesn't work: the core entrypoint is `praxis -c /etc/praxis/config.yaml`, and
    a second `--config` exits with `cannot be used multiple times` (checked on the e2e image).
  - AI image config lookup: `-c`, `PRAXIS_CONFIG`, `./praxis.yaml` (WORKDIR `/etc/praxis`),
    then a compiled-in loopback-only default; the image ships no config file. The core
    image ships `/etc/praxis/config.yaml` and passes it with `-c`.
  - Other differences: health/admin port 9901 (AI) vs 9902 (core); AI has no `--version`.
  - Options considered: `praxis` symlink in the AI image; core image moving `-c` to `CMD`
    so the controller can set args only; controller dropping command/args and mounting at
    `/etc/praxis` plus `PRAXIS_CONFIG`; a Proxy command override. Chosen: symlink, filed
    as making the AI image closer to a drop-in replacement (ai#2296, fixed by ai#2297;
    released in v0.14.0).
- Runtime image: Responses filters need the `-experimental` tag, not the standard one.
- Top-level clusters: praxis-ai v0.15 replaced `openai_responses_compact.inference_url` /
  `allow_private_inference_url` with a required `cluster` naming a top-level cluster
  (ai#2440); with the old config the pod exits with `inference_url was removed`. `http_callout`,
  `external_metering`, the MCP broker and the native Files S3 store also need top-level
  clusters. Core renders typed `spec.clusters` with optional extra `config` (#169).
- Status: while the new pod crash-looped on the bad v0.15 config, the Proxy reported
  `Programmed=True` and `Ready=False RollingOut "1/1 updated, 1/1 ready"` (the ready replica
  was the old pod). Runtime config errors only show up at pod start.
- Without per-host trust or `allowPrivateUpstreams`, hostname endpoints
  resolving to a private IP fail with 502 inside the IRR
  step; `allowPrivateEndpoints` only covers IP literals. MCP connector callouts fail with
  `SsrfBlocked` for DNS names and IP literals alike. Fixed by gateway-controller #114
  (`insecureOptions.allowPrivateUpstreams`).
- Upstream hostnames don't need `allowPrivateUpstreams`: the `load_balancer` cluster's
  `trusted_private_endpoints` (inside `inlineFilter.config`) relaxes only the listed host,
  only to RFC 1918 / unique-local, and is the narrower option Praxis recommends. Verified
  with `41-proxy-trusted.yaml`:
  with `allowPrivateUpstreams` removed and the sim host trusted, inference, compaction and
  web search work; MCP fails with `SsrfBlocked`. The MCP client, Files API
  (`openai_file_resolve`) and NeMo guardrails callouts only honour the global flag, so
  `allowPrivateUpstreams` is still needed for in-cluster MCP and Files.
- Private-target opt-ins are inconsistent across filters: `allow_private_database_url`
  (store, conversations), `allow_private_inference_url` (compact, before v0.15), cluster
  `trusted_private_endpoints` (upstreams), global `allow_private_upstreams` (MCP,
  Files callouts).
- Runtime: the web search `base_url` callout reaches an in-cluster Service DNS name
  without `allow_private_upstreams`, although the ai source says it is gated by it
  ([issues-praxis-ai-runtime.md](issues-praxis-ai-runtime.md)).
- `openai_responses_store` / `openai_conversations` reject DNS names and private
  addresses in `database_url` unless `allow_private_database_url: true`. An in-cluster
  Postgres Service needs this "dev/test" opt-in. Expressible in `inlineFilter.config`,
  but not covered by `insecureOptions`.
- Postgres TLS: `ssl_mode` defaults to `verify-full`; `ssl_root_cert` and client certs are
  file paths. Core supports mounted filter files (#137); the POC uses `ssl_mode: disable`.
- The store connection settings (URL, TLS, private opt-in) are repeated in
  `openai_conversations` and `openai_responses_store`; a store Secret/ref rendered into
  both would remove the duplication.
- Rollout model: `computeStartupRevision` hashes listeners, admin, `insecureOptions`,
  image and `secretEnv`; changing any of them rolls the pods (observed for image,
  `secretEnv`, `insecureOptions`). Filter chain changes do not roll (contrary to the #82
  review note): the ConfigMap updates in place and Praxis hot-reloads after the kubelet
  volume sync (35-60s). `Ready` stays `True` meanwhile with the old config serving.
- Runtime: MCP responses include the lowered `function_call` item next to `mcp_call`
  ([issues-praxis-ai-runtime.md](issues-praxis-ai-runtime.md)).
- `openai_responses_request` `on_invalid` covers only bodies that fail to parse
  (`{not json` gets a 400); schema-invalid JSON such as `{"input":42}` reaches the
  backend by design.
