#!/usr/bin/env bash
# Usage: tests/run.sh  (needs docker; builds the add-on and checks routing against fake upstreams)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IMAGE="litellm-addon-test"
NET="litellm-addon-test"
KEY="sk-test-master-key"
# Inside the repo: Colima only shares $HOME, a /var/folders mount shows up as an empty dir.
WORK="$(mktemp -d "$ROOT/.test-work.XXXXXX")"
PORT="${TEST_PORT:-14000}"
FAILED=0

cleanup() {
  docker rm -f addon upstream-a upstream-b upstream-down >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1"; FAILED=1; }

chat() {
  curl -s -o "$WORK/body" -w '%{http_code}' "http://127.0.0.1:$PORT/v1/chat/completions" \
    -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' \
    -d "{\"model\":\"$1\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}"
}

content() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["choices"][0]["message"]["content"])' "$WORK/body"; }

write_options() { cat > "$WORK/$1.json"; }

run_expect_config_error() {
  local name="$1" expected="$2" out code
  set +e
  out="$(docker run --rm -v "$WORK/$name.json:/data/options.json:ro" "$IMAGE" 2>&1)"
  code=$?
  set -e
  if [[ $code -eq 1 && "$out" == *"$expected"* ]]; then pass "$name refused at start"; else fail "$name: exit $code, output: $out"; fi
}

docker build -q -t "$IMAGE" "$ROOT" >/dev/null
docker network create "$NET" >/dev/null
for u in a b down; do
  fail_flag=0; [[ $u == down ]] && fail_flag=1
  docker run -d --name "upstream-$u" --network "$NET" -e UPSTREAM_NAME="$u" -e UPSTREAM_FAIL="$fail_flag" \
    -v "$ROOT/tests/fake_upstream.py:/srv/fake_upstream.py:ro" python:3.13-alpine python /srv/fake_upstream.py >/dev/null
done

write_options valid <<EOF
{
  "master_key": "$KEY",
  "env_vars": [{"name": "KEY_A", "value": "dummy-a"}, {"name": "OPENAI_API_KEY", "value": "dummy-default"}],
  "models": [
    {"name": "primary", "model": "openai/fake", "api_key_env": "KEY_A", "api_base": "http://upstream-a:8000/v1"},
    {"name": "pool", "model": "openai/fake", "api_base": "http://upstream-a:8000/v1"},
    {"name": "pool", "model": "openai/fake", "api_base": "http://upstream-b:8000/v1"},
    {"name": "flaky", "model": "openai/fake", "api_base": "http://upstream-down:8000/v1"}
  ],
  "fallbacks": [{"model": "flaky", "fallback_to": "primary"}],
  "routing_strategy": "simple-shuffle",
  "num_retries": 0,
  "log_level": "info"
}
EOF

docker run -d --name addon --network "$NET" -p "127.0.0.1:$PORT:4000" \
  -v "$WORK/valid.json:/data/options.json:ro" "$IMAGE" >/dev/null

for _ in $(seq 1 90); do
  curl -sf "http://127.0.0.1:$PORT/health/liveliness" >/dev/null 2>&1 && break
  sleep 1
done
if curl -sf "http://127.0.0.1:$PORT/health/liveliness" >/dev/null 2>&1; then pass "proxy healthy"; else
  fail "proxy never became healthy"; docker logs addon 2>&1 | tail -40; exit 1
fi

code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/v1/models")
[[ $code == 401 ]] && pass "request without key rejected (401)" || fail "request without key got $code"

models=$(curl -s "http://127.0.0.1:$PORT/v1/models" -H "Authorization: Bearer $KEY" \
  | python3 -c 'import json,sys; print(",".join(sorted(m["id"] for m in json.load(sys.stdin)["data"])))')
[[ $models == "flaky,pool,primary" ]] && pass "models listed: $models" || fail "models listed: $models"

code=$(chat primary)
[[ $code == 200 && "$(content)" == "served-by:a" ]] && pass "primary routed to upstream a" || fail "primary: $code $(cat "$WORK/body")"

seen=""
for _ in $(seq 1 20); do
  [[ $(chat pool) == 200 ]] && seen+="$(content) "
done
[[ $seen == *served-by:a* && $seen == *served-by:b* ]] && pass "pool load-balanced across a and b" || fail "pool only saw: $seen"

code=$(chat flaky)
[[ $code == 200 && "$(content)" == "served-by:a" ]] && pass "flaky fell back to primary" || fail "flaky: $code $(cat "$WORK/body")"

python3 - "$WORK/valid.json" "$WORK/no_key.json" <<'PY'
import json, sys
o = json.load(open(sys.argv[1])); o["master_key"] = ""; json.dump(o, open(sys.argv[2], "w"))
PY
run_expect_config_error no_key "'master_key' is required"

python3 - "$WORK/valid.json" "$WORK/bad_fallback.json" <<'PY'
import json, sys
o = json.load(open(sys.argv[1])); o["fallbacks"] = [{"model": "flaky", "fallback_to": "nope"}]; json.dump(o, open(sys.argv[2], "w"))
PY
run_expect_config_error bad_fallback "unknown model(s): nope"

python3 - "$WORK/valid.json" "$WORK/missing_env.json" <<'PY'
import json, sys
o = json.load(open(sys.argv[1])); o["env_vars"] = []; json.dump(o, open(sys.argv[2], "w"))
PY
run_expect_config_error missing_env "api_key_env 'KEY_A'"

exit $FAILED
