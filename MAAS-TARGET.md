# Tenant Proxy example for AIGC

[50-maas-input.yaml](50-maas-input.yaml) shows the proposed
[MaaS #2009](https://github.com/opendatahub-io/models-as-a-service/pull/2009) inputs.
[50-proxy-maas.yaml](50-proxy-maas.yaml) is the hand-written output for one model.
Only the Proxy runs on kind. The simulator stands in for a resolved model Service.

## Where Responses fits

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

## Run on a disposable kind cluster

Requires the Core Proxy CRD and controller, default storage, kubectl, bash, openssl,
curl with `--json`, and jq. Run from this directory with a fresh `maas-target` namespace.

```bash
kubectl create namespace maas-target
openssl rand -hex 16 | tr -d '\n' | kubectl -n maas-target create secret generic postgres --from-file=password=/dev/stdin
for file in 10-sim.yaml 11-postgres.yaml; do
  sed 's/namespace: responses-poc/namespace: maas-target/' "$file" | kubectl apply -f -
done
kubectl -n maas-target rollout status deploy/postgres --timeout=180s
kubectl -n maas-target rollout status deploy/sim --timeout=180s
kubectl apply -f 50-proxy-maas.yaml
kubectl -n maas-target wait --for=condition=Ready proxy/tenant --timeout=180s
kubectl -n maas-target port-forward svc/tenant 18085:8080
```

In another terminal, run `bash test-maas.sh`. Stop port-forward with Ctrl-C.
To discard this example and its Postgres data, delete the `maas-target` namespace.

## What the test proves

Verified on kind with ai `0.15.1-experimental`, llm-d-inference-sim v1.2.0 and
Postgres 17: direct Chat, translated Responses, continuation, streamed persistence,
two-turn conversations and owner-only deletion. Missing subject returns 401. A
different subject gets 404 on reads and deletion, and 400 on continuation.

The client supplies `x-poc-subject` to simulate a trusted boundary. Anyone reaching
this POC can choose a subject. MaaS must supply verified tenant UID, issuer and
subject, authorize local operations before they return, and keep internal identity
out of external provider requests. The POC projects test identity to the simulator only.

The POC uses password auth without TLS. The proposed grid binary needs client
certificates. Real policy enforcement, usage attribution, grid integration and
MaaS reconciliation remain separate integration work.
