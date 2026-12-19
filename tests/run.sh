#!/usr/bin/env bash
# Usage: tests/run.sh  (needs docker; builds the add-on and checks it against fake upstream providers)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IMAGE="litellm-addon-test"
NET="litellm-addon-test"
VOLUME="litellm-addon-test-data"
GEN_VOLUME="litellm-addon-test-gen"
KEY="sk-test-master-key"
UI_PASSWORD="ui-test-password"
# Inside the repo: Colima only shares $HOME, a /var/folders mount shows up as an empty dir.
WORK="$(mktemp -d "$ROOT/.test-work.XXXXXX")"
PORT="${TEST_PORT:-14000}"
BASE="http://127.0.0.1:$PORT"
FAILED=0

cleanup() {
  docker rm -f addon ext-pg fake-supervisor upstream-a upstream-b upstream-down >/dev/null 2>&1 || true
  docker volume rm "$VOLUME" "$GEN_VOLUME" >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1"; FAILED=1; }

chat() {
  local model="$1" key="${2:-$KEY}"
  curl -s -o "$WORK/body" -w '%{http_code}' "$BASE/v1/chat/completions" \
    -H "Authorization: Bearer $key" -H 'Content-Type: application/json' \
    -d "{\"model\":\"$model\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}"
}

api() {
  local method="$1" path="$2" data="${3:-}"
  curl -s -X "$method" "$BASE$path" -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' ${data:+-d "$data"}
}

content() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["choices"][0]["message"]["content"])' "$WORK/body"; }
json_get() { python3 -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {"d": d}))' "$1"; }

wait_healthy() {
  local name="$1"
  for _ in $(seq 1 120); do
    [[ "$(curl -s -m 2 "$BASE/health/readiness" | json_get 'd.get("db")' 2>/dev/null)" == "connected" ]] && return 0
    if [[ "$(docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null)" != "true" ]]; then break; fi
    sleep 1
  done
  docker logs "$name" 2>&1 | tail -40
  return 1
}

write_options() { cat > "$WORK/$1.json"; }

derive_options() {
  local from="$1" to="$2" expr="$3"
  python3 - "$WORK/$from.json" "$WORK/$to.json" "$expr" <<'PY'
import json, sys
o = json.load(open(sys.argv[1])); exec(sys.argv[3]); json.dump(o, open(sys.argv[2], "w"))
PY
}

run_expect_config_error() {
  local name="$1" expected="$2" out code
  set +e
  out="$(docker run --rm -v "$WORK/$name.json:/data/options.json:ro" "$IMAGE" 2>&1)"
  code=$?
  set -e
  if [[ $code -eq 1 && "$out" == *"$expected"* ]]; then pass "$name refused at start"; else fail "$name: exit $code, output: $(tail -5 <<<"$out")"; fi
}

start_addon() {
  docker run -d --name addon --network "$NET" -p "127.0.0.1:$PORT:4000" \
    -v "$VOLUME:/data" -v "$WORK/valid.json:/data/options.json:ro" "$IMAGE" >/dev/null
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
  "ui_username": "admin",
  "ui_password": "$UI_PASSWORD",
  "env_vars": [{"name": "KEY_A", "value": "dummy-a"}, {"name": "OPENAI_API_KEY", "value": "dummy-default"},
               {"name": "MISTRAL_API_KEY", "value": "dummy-mistral"}],
  "models": [
    {"name": "primary", "model": "openai/fake", "api_key_env": "KEY_A", "api_base": "http://upstream-a:8000/v1"},
    {"name": "pool", "model": "openai/fake", "api_base": "http://upstream-a:8000/v1"},
    {"name": "pool", "model": "openai/fake", "api_base": "http://upstream-b:8000/v1"},
    {"name": "flaky", "model": "openai/fake", "api_base": "http://upstream-down:8000/v1"},
    {"name": "capped", "model": "mistral/mistral-large-latest", "api_base": "http://upstream-b:8000/v1"}
  ],
  "fallbacks": [{"model": "flaky", "fallback_to": "primary"}],
  "provider_budgets": [{"provider": "mistral", "budget_usd": 0.000001, "period": "1d"}],
  "routing_strategy": "simple-shuffle",
  "num_retries": 0,
  "log_level": "info"
}
EOF

start_addon
if wait_healthy addon; then pass "proxy healthy with bundled database connected"; else fail "proxy never became healthy"; exit 1; fi

procs=$(docker exec addon ps -o user,args)
root_procs=$(awk 'NR > 1 && $1 == "root" && $0 !~ /opt\/addon\/run.py|ps -o/' <<<"$procs")
[[ -z $root_procs && $procs == *"nonroot"*"litellm --config"* && $procs == *"nonroot"*"postgres -D"* ]] \
  && pass "only the supervisor runs as root, LiteLLM and PostgreSQL as nonroot" || fail "process owners: $procs"

code=$(curl -s -o /dev/null -w '%{http_code}' "$BASE/v1/models")
[[ $code == 401 ]] && pass "request without key rejected (401)" || fail "request without key got $code"

models=$(api GET /v1/models | json_get '",".join(sorted(m["id"] for m in d["data"]))')
[[ $models == "capped,flaky,pool,primary" ]] && pass "models listed: $models" || fail "models listed: $models"

code=$(chat primary)
[[ $code == 200 && "$(content)" == "served-by:a" ]] && pass "primary routed to upstream a" || fail "primary: $code $(cat "$WORK/body")"

seen=""
for _ in $(seq 1 20); do
  [[ $(chat pool) == 200 ]] && seen+="$(content) "
done
[[ $seen == *served-by:a* && $seen == *served-by:b* ]] && pass "pool load-balanced across a and b" || fail "pool only saw: $seen"

code=$(chat flaky)
[[ $code == 200 && "$(content)" == "served-by:a" ]] && pass "flaky fell back to primary" || fail "flaky: $code $(cat "$WORK/body")"

codes=""
for _ in $(seq 1 10); do codes+="$(chat capped) "; sleep 1; done
[[ $codes == 200* && $codes == *" 4"* ]] && grep -qi "budget" "$WORK/body" && pass "provider budget blocks mistral once spent ($codes)" || fail "provider budget codes: $codes $(cat "$WORK/body")"

code=$(curl -s -o /dev/null -w '%{http_code}' -L "$BASE/ui/")
[[ $code == 200 ]] && pass "admin UI served" || fail "admin UI got $code"
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$BASE/login" -d "username=admin&password=$UI_PASSWORD")
[[ $code == 303 ]] && pass "UI login with ui_password accepted" || fail "UI login got $code"
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$BASE/login" -d "username=admin&password=wrong")
[[ $code == 401 ]] && pass "UI login with wrong password rejected" || fail "UI wrong login got $code"

vkey=$(api POST /key/generate '{"rpm_limit": 1, "key_alias": "test-limited"}' | json_get 'd["key"]')
c1=$(chat primary "$vkey"); c2=$(chat primary "$vkey")
[[ $c1 == 200 && $c2 == 429 ]] && pass "virtual key rpm_limit=1 enforced (200 then 429)" || fail "virtual key rpm codes: $c1 $c2 $(cat "$WORK/body")"

api POST /model/new '{"model_name": "ui-added", "litellm_params": {"model": "openai/fake", "api_base": "http://upstream-b:8000/v1", "api_key": "dummy"}}' >/dev/null

start=$(date +%s)
docker stop -t 45 addon >/dev/null
elapsed=$(( $(date +%s) - start ))
exit_code=$(docker inspect -f '{{.State.ExitCode}}' addon)
docker logs addon 2>&1 | grep -q "database system is shut down" && clean=yes || clean=no
[[ $exit_code == 0 && $clean == yes && $elapsed -lt 40 ]] && pass "stop is clean (exit 0, postgres shut down, ${elapsed}s)" \
  || fail "stop: exit=$exit_code clean_pg_shutdown=$clean elapsed=${elapsed}s"

docker rm addon >/dev/null
start_addon
if wait_healthy addon; then pass "restarted on the same data"; else fail "restart never became healthy"; exit 1; fi
docker logs addon 2>&1 | grep -q "not properly shut down" && fail "postgres recovered from an unclean shutdown" || pass "no crash recovery on restart"

models=$(api GET /v1/models | json_get '",".join(sorted(m["id"] for m in d["data"]))')
[[ $models == *ui-added* ]] && pass "model added through the API persisted" || fail "models after restart: $models"
code=$(chat ui-added)
[[ $code == 200 && "$(content)" == "served-by:b" ]] && pass "persisted model routes" || fail "ui-added: $code $(cat "$WORK/body")"
code=$(chat primary "$vkey")
[[ $code == 200 ]] && pass "virtual key persisted" || fail "virtual key after restart: $code $(cat "$WORK/body")"

docker run -d --name ext-pg --network "$NET" -e POSTGRES_PASSWORD=pw -e POSTGRES_DB=ext postgres:17-alpine >/dev/null
derive_options valid external 'o["database_url"] = "postgresql://postgres:pw@ext-pg:5432/ext"'
docker rm -f addon >/dev/null
docker run -d --name addon --network "$NET" -p "127.0.0.1:$PORT:4000" -v "$WORK/external.json:/data/options.json:ro" "$IMAGE" >/dev/null
if wait_healthy addon; then pass "external database_url connected"; else fail "external database never connected"; fi
tables=$(docker exec ext-pg psql -U postgres -d ext -tAc "select count(*) from information_schema.tables where table_schema='public'")
[[ $tables -gt 50 ]] && pass "schema created in external database ($tables tables)" || fail "external tables: $tables"
docker exec addon sh -c 'test ! -e /data/postgres' && pass "no bundled database started" || fail "bundled database created despite database_url"

derive_options external no_secrets 'del o["master_key"]; del o["ui_password"]'
start_generated() {
  docker rm -f addon >/dev/null 2>&1 || true
  docker run -d --name addon --network "$NET" -p "127.0.0.1:$PORT:4000" "$@" \
    -v "$GEN_VOLUME:/data" -v "$WORK/no_secrets.json:/data/options.json:ro" "$IMAGE" >/dev/null
}
generated() { docker exec addon cat /data/generated-secrets.json | json_get "d['$1']"; }

start_generated
if wait_healthy addon; then pass "starts without master_key nor ui_password"; else fail "no-secret start never became healthy"; fi
gen_key=$(generated master_key); gen_pw=$(generated ui_password)
mode=$(docker exec addon stat -c '%a %u' /data/generated-secrets.json)
[[ $gen_key == sk-* && ${#gen_key} -ge 40 && ${#gen_pw} -ge 20 && $mode == "600 0" ]] \
  && pass "secrets generated without Supervisor, stored root-only (mode $mode)" || fail "generated: key=${#gen_key} chars pw=${#gen_pw} chars mode=$mode"
code=$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $gen_key" "$BASE/v1/models")
login=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$BASE/login" -d "username=admin&password=$gen_pw")
[[ $code == 200 && $login == 303 ]] && pass "generated master_key and ui_password work" || fail "generated secrets: api=$code login=$login"
start_generated
wait_healthy addon >/dev/null || true
[[ "$(generated master_key)" == "$gen_key" && "$(generated ui_password)" == "$gen_pw" ]] \
  && pass "generated secrets stable across restarts" || fail "generated secrets changed after restart"

docker run -d --name fake-supervisor --network "$NET" \
  -v "$ROOT/tests/fake_supervisor.py:/srv/fake_supervisor.py:ro" python:3.13-alpine python /srv/fake_supervisor.py >/dev/null
start_generated -e SUPERVISOR_TOKEN=test-supervisor-token -e ADDON_SUPERVISOR_URL=http://fake-supervisor:8000
wait_healthy addon >/dev/null || true
saved=$(docker exec fake-supervisor wget -qO- http://127.0.0.1:8000/)
saved_key=$(json_get 'd["options"]["master_key"]' <<<"$saved"); saved_pw=$(json_get 'd["options"]["ui_password"]' <<<"$saved")
saved_models=$(json_get 'len(d["options"]["models"])' <<<"$saved")
[[ $saved_key == "$gen_key" && $saved_pw == "$gen_pw" && $saved_models == 5 ]] \
  && pass "secrets written back to the add-on options, other options kept" || fail "supervisor received: $saved"
docker exec addon sh -c 'test ! -e /data/generated-secrets.json' && pass "fallback secrets file removed once saved in options" \
  || fail "fallback file still present after Supervisor save"
nonroot_pids=$(docker exec addon ps -o pid,user | awk '$2 == "nonroot" {print $1}' | tr '\n' ' ')
leaks=$(docker exec -u 65532 addon sh -c "for p in $nonroot_pids; do grep -l SUPERVISOR_TOKEN /proc/\$p/environ 2>/dev/null; done; true")
[[ -n $nonroot_pids && -z $leaks ]] && pass "Supervisor token not inherited by LiteLLM or PostgreSQL" \
  || fail "token visible in: ${leaks:-none} (nonroot pids: ${nonroot_pids:-none})"

derive_options valid bad_fallback 'o["fallbacks"] = [{"model": "flaky", "fallback_to": "nope"}]'
run_expect_config_error bad_fallback "unknown model(s): nope"
derive_options valid missing_env 'o["env_vars"] = []'
run_expect_config_error missing_env "api_key_env 'KEY_A'"

exit $FAILED
