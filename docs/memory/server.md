# Memory HTTP service

Host the memory on a server: the files live on the server, the CLI / apps /
browsers keep using the same memory tools over HTTP. Embeddings work in
both places — computed on the server (its own model or an OpenAI-compatible
endpoint) or on the client (local provider, hybrid computed client-side) —
and the package supports both modes behind one API.

Issue: [#9](https://github.com/IstiN/flutter_agent_memory/issues/9).

## Run the service

```sh
# from the repo, or the compiled binary from the release assets
dart run bin/memory_server.dart \
  --dir /var/lib/fa/memory \
  --port 8787 \
  --token-env FA_MEMORY_TOKEN
# optional embeddings on the server (OpenAI-compatible /embeddings):
#   --embedding-endpoint https://api.example/v1 --embedding-model text-embedding-3-small \
#   --embedding-key-env OPENAI_API_KEY [--embedding-db /var/lib/fa/memory/embeddings.sqlite] [--reindex]
```

- Auth: `Authorization: Bearer $FA_MEMORY_TOKEN` on every route except
  `GET /v1/health`. Fail-closed: no token configured → the process refuses to
  start unless `--allow-anonymous` is passed explicitly.
- `--port` defaults to `$PORT` (Cloud Run) then `8787`.
- CORS: every response carries `Access-Control-Allow-Origin` etc. and
  `OPTIONS` preflight is answered — a browser (e.g. aiin.by web) can call the
  service directly.

## API

| Route | What it does |
|---|---|
| `GET /v1/health` | liveness + version + capability flags + embeddings state (public) |
| `POST /v1/remember` | `rememberNote/Answer/Question` → `{record, created, matchedBy}` |
| `POST /v1/preview` | dry-run (`previewNote`) — zero writes |
| `POST /v1/list` | `list(type, tags, limit, sensitive)` → `{records}` |
| `POST /v1/search` | `{query, limit, type, tags, includeSensitive, mode: lexical\|hybrid}` → `{mode, hits}` |
| `GET /v1/record/{id}` | record or 404 |
| `PATCH /v1/record/{id}` | `updateRecord` (text/tags/importance/sensitive) |
| `DELETE /v1/record/{id}` | `deleteRecord` (tombstone) |
| `POST /v1/delete-by-text` | `deleteRecordByText` → `{deletedIds}` |
| `POST /v1/find-duplicate` | `findDuplicate(text)` |
| `POST /v1/merge` | `mergeRecords(keepId, dropIds, …)` |
| `POST /v1/reindex` | embedding index pass (`rebuild`) → report |

## Client

Web-safe (`package:http`, no `dart:io`) — runs in CLI, AOT binaries, Flutter
apps and the browser:

```dart
import 'package:flutter_agent_memory/memory_client.dart';

final config = MemoryClientConfig.fromJson(yamlMap, env: env);
final client = MemoryHttpClient.fromConfig(config);

final wrote = await client.rememberNote('Tesla is my car.', tags: ['car']);
final hits = await client.search('как меня зовут', includeSensitive: false);
```

### Config contract

```yaml
memory:
  backend: server          # server | local (local = files under .fah/memory, as before)
  server:
    url: https://memory.example
    tokenEnv: FA_MEMORY_TOKEN   # bearer token, env var name (never inline)
    timeoutMs: 15000
  embeddings:
    mode: auto             # auto | server | local | none
    model: embeddinggemma-2-text-270m
    endpoint: null         # OpenAI-compatible baseUrl for /embeddings
    apiKeyEnv: null
  includeSensitive: true
```

## Deploy (Cloud Run)

```sh
docker build -t memory-server .
docker tag memory-server us-central1-docker.pkg.dev/$PROJECT/fa/memory-server:0.4.0
docker push us-central1-docker.pkg.dev/$PROJECT/fa/memory-server:0.4.0
gcloud run deploy memory-server \
  --image us-central1-docker.pkg.dev/$PROJECT/fa/memory-server:0.4.0 \
  --region us-central1 --allow-unauthenticated \
  --set-env-vars FA_MEMORY_TOKEN=$FA_MEMORY_TOKEN
```

The service reads `$PORT`. `--allow-unauthenticated` is fine because the
service enforces its own bearer token. Mount a volume (Cloud Run volume /
GCS FUSE) at `/data/memory` to persist the files.

## Embeddings

- **Server-side**: `MemoryEmbeddingIndex` + a `MemoryEmbeddingProvider` —
  local (e.g. litertlm adapter) or `MemoryOpenAiEmbeddingProvider`
  (OpenAI-compatible `/embeddings`). `/v1/reindex` fills the sqlite sidecar
  index; `search` defaults to `hybrid` when a provider is configured and
  degrades to `lexical` otherwise.
- **Client-side**: keep `embeddings.mode: local` and compute hybrid with
  `MemorySearch` + a local provider; the server stays lexical.
