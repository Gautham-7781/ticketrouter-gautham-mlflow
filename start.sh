#!/bin/sh
set -eu

export _MLFLOW_SERVER_FILE_STORE='sqlite:///file:/app/mlflow.db?mode=ro&uri=true'
export _MLFLOW_SERVER_REGISTRY_STORE='sqlite:///file:/app/mlflow.db?mode=ro&uri=true'
export _MLFLOW_SERVER_ARTIFACT_ROOT='file:///tmp/unavailable-artifacts'
export _MLFLOW_SERVER_SERVE_ARTIFACTS=false

export MLFLOW_SERVER_ENABLE_JOB_EXECUTION=false
export MLFLOW_ENABLE_REMOTE_ASSISTANT=false
export MLFLOW_SERVER_ENABLE_MCP=false
export MLFLOW_SERVER_ALLOWED_HOSTS="${RENDER_EXTERNAL_HOSTNAME:-localhost},localhost:*,127.0.0.1:*"
# MLflow treats AJAX POST requests as state-changing even when they only search.
# Trust only our dashboard origin, while NGINX and SQLite still block writes.
export MLFLOW_SERVER_CORS_ALLOWED_ORIGINS="https://${RENDER_EXTERNAL_HOSTNAME:-localhost:10000}"

# Keep glibc from allocating separate large heaps for every request thread.
export MALLOC_ARENA_MAX=2
export MALLOC_TRIM_THRESHOLD_=65536
export OPENBLAS_NUM_THREADS=1
export OMP_NUM_THREADS=1
export MKL_NUM_THREADS=1

python -m uvicorn readonly_app:app \
    --host 127.0.0.1 \
    --port 5000 \
    --workers 1 &

MLFLOW_PID=$!

python - <<'PY'
import urllib.request
import time
import json
import sqlite3
with sqlite3.connect("file:/app/mlflow.db?mode=ro", uri=True) as db:
    expected = db.execute("SELECT count(*) FROM runs WHERE experiment_id=1 AND lifecycle_stage='active'").fetchone()[0]
assert expected > 0

for _ in range(180):
    try:
        request = urllib.request.Request(
            "http://127.0.0.1:5000/api/2.0/mlflow/runs/search",
            data=b'{"experiment_ids": ["1"]}',
            headers={"Content-Type": "application/json"}
        )
        with urllib.request.urlopen(request, timeout=5) as response:
            runs = json.load(response)["runs"]
            if len(runs) == expected:
                print("MLflow ready. All expected runs loaded.")
                break
    except Exception:
        pass
    time.sleep(1)
else:
    raise RuntimeError("MLflow readiness check failed")
# Verify the actual GraphQL read path used by the browser, not just REST.
graphql_url = "http://127.0.0.1:5000/graphql"
query = """query MlflowGetExperimentQuery($input: MlflowGetExperimentInput!)
@component(name: "MLflow.ExperimentRunTracking") {
  mlflowGetExperiment(input: $input) { experiment { experimentId name } apiError { code message } }
}"""
payload = {"operationName": "MlflowGetExperimentQuery", "query": query,
           "variables": {"input": {"experimentId": "1"}}}
def graphql_request(data):
    return urllib.request.urlopen(urllib.request.Request(
        graphql_url, data=json.dumps(data).encode(),
        headers={"Content-Type": "application/json"}), timeout=20)
with graphql_request(payload) as response:
    result = json.load(response)
    assert not result.get("errors"), result
    assert result["data"]["mlflowGetExperiment"]["experiment"]["name"] == "ticket-router", result
print("GraphQL experiment read passed.", flush=True)
from urllib.error import HTTPError
try:
    with graphql_request({"query": "mutation { testMutation(inputString: \"blocked\") { output } }"}):
        raise RuntimeError("GraphQL mutation was not blocked")
except HTTPError as exc:
    assert exc.code == 403, exc
print("GraphQL write guard passed.", flush=True)
PY

sed "s/__PORT__/${PORT:-10000}/g" \
    /app/nginx.conf > /tmp/nginx.conf

nginx -t -c /tmp/nginx.conf
nginx -c /tmp/nginx.conf -g 'daemon off;' &
NGINX_PID=$!
trap 'kill "$NGINX_PID" "$MLFLOW_PID" 2>/dev/null || true' EXIT
trap 'exit 0' TERM INT

# Exercise the actual public proxy instead of bypassing NGINX.
python - <<'PY'
import json, os, time, urllib.request, sqlite3
with sqlite3.connect("file:/app/mlflow.db?mode=ro", uri=True) as db:
    expected = db.execute("SELECT count(*) FROM runs WHERE experiment_id=1 AND lifecycle_stage='active'").fetchone()[0]
from urllib.error import HTTPError, URLError
base = "http://127.0.0.1:" + os.environ.get("PORT", "10000")
origin = os.environ["MLFLOW_SERVER_CORS_ALLOWED_ORIGINS"]
def read(path, data=None, request_origin=origin):
    encoded = None if data is None else json.dumps(data).encode()
    req = urllib.request.Request(base + path, data=encoded,
        headers={"Content-Type": "application/json", "Origin": request_origin,
                 "Host": os.environ.get("RENDER_EXTERNAL_HOSTNAME", "localhost")})
    with urllib.request.urlopen(req, timeout=30) as response:
        return json.load(response)
for attempt in range(30):
    try:
        result = read("/ajax-api/2.0/mlflow/runs/search", {"experiment_ids": ["1"]})
        assert len(result["runs"]) == expected, "Unexpected run count"
        break
    except (URLError, TimeoutError):
        if attempt == 29:
            raise
        time.sleep(1)
print("NGINX public run search: all expected runs loaded.", flush=True)
for path in ("logged-models/search", "experiments/search-datasets"):
    result = read("/ajax-api/2.0/mlflow/" + path, {"experiment_ids": ["1"]})
    print("NGINX public " + path + ": OK", flush=True)
try:
    read("/ajax-api/2.0/mlflow/experiments/create", {})
    raise RuntimeError("Write endpoint was not blocked")
except HTTPError as exc:
    assert exc.code == 403, exc
print("NGINX public write protection: PASSED", flush=True)
try:
    read("/ajax-api/2.0/mlflow/runs/search", {"experiment_ids": ["1"]},
         request_origin="https://untrusted.example")
    raise RuntimeError("Untrusted browser origin was not blocked")
except HTTPError as exc:
    assert exc.code == 403, exc
print("Browser-origin read and cross-origin rejection: PASSED", flush=True)
PY

# Report actual container memory instead of measuring only one process.
# Exit if either server stops, so Render can restart cleanly.
while kill -0 "$MLFLOW_PID" 2>/dev/null && kill -0 "$NGINX_PID" 2>/dev/null; do
    if [ -r /sys/fs/cgroup/memory.current ]; then
        echo "Container memory: $(cat /sys/fs/cgroup/memory.current) bytes"
    elif [ -r /sys/fs/cgroup/memory/memory.usage_in_bytes ]; then
        echo "Container memory: $(cat /sys/fs/cgroup/memory/memory.usage_in_bytes) bytes"
    fi
    sleep 15
done
echo "A required server has stopped" >&2
exit 1

