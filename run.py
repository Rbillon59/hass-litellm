import json
import os
import signal
import subprocess
import sys
import time

import yaml

OPTIONS_PATH = os.environ.get("ADDON_OPTIONS_PATH", "/data/options.json")
USER_CONFIG_PATH = os.environ.get("ADDON_USER_CONFIG_PATH", "/config/config.yaml")
PGDATA = os.environ.get("ADDON_PGDATA", "/data/postgres")
GENERATED_CONFIG_PATH = "/tmp/litellm-config.yaml"
PG_SOCKET_DIR = "/tmp/postgresql"
NONROOT_UID = NONROOT_GID = 65532
PG_USER = "litellm"
PG_DB = "litellm"
BUNDLED_DB_URL = f"postgresql://{PG_USER}@127.0.0.1:5432/{PG_DB}"
ENTRYPOINT = "/app/docker-entrypoint.sh"
PORT = "4000"
STOP_TIMEOUT = 20


class ConfigError(Exception):
    pass


def log(msg):
    print(f"[litellm-addon] {msg}", flush=True)


def build_config(opts, env):
    models = opts.get("models") or []
    model_list = []
    for m in models:
        params = {"model": m["model"]}
        key_env = m.get("api_key_env")
        if key_env:
            if key_env not in env:
                raise ConfigError(
                    f"model '{m['name']}' uses api_key_env '{key_env}', "
                    "which is not defined in 'env_vars'"
                )
            params["api_key"] = f"os.environ/{key_env}"
        for field in ("api_base", "rpm", "tpm"):
            if m.get(field) not in (None, ""):
                params[field] = m[field]
        model_list.append({"model_name": m["name"], "litellm_params": params})

    names = {m["name"] for m in models}
    fallbacks = []
    for f in opts.get("fallbacks") or []:
        targets = [t.strip() for t in f["fallback_to"].split(",") if t.strip()]
        unknown = [n for n in [f["model"], *targets] if n not in names]
        if unknown:
            raise ConfigError(f"fallbacks reference unknown model(s): {', '.join(unknown)}")
        fallbacks.append({f["model"]: targets})

    router_settings = {
        "routing_strategy": opts.get("routing_strategy", "simple-shuffle"),
        "num_retries": opts.get("num_retries", 2),
    }
    if fallbacks:
        router_settings["fallbacks"] = fallbacks

    budgets = {}
    for b in opts.get("provider_budgets") or []:
        budgets[b["provider"]] = {"budget_limit": b["budget_usd"], "time_period": b["period"]}
    if budgets:
        router_settings["provider_budget_config"] = budgets

    config = {"router_settings": router_settings, "general_settings": {"store_model_in_db": True}}
    if model_list:
        config["model_list"] = model_list
    return config


def as_nonroot(cmd, **kwargs):
    return subprocess.Popen(cmd, user=NONROOT_UID, group=NONROOT_GID, extra_groups=[], **kwargs)


def run_as_nonroot(cmd):
    proc = as_nonroot(cmd)
    if proc.wait() != 0:
        raise ConfigError(f"'{' '.join(cmd)}' failed with exit code {proc.returncode}")


def postgres_major():
    out = subprocess.run(["postgres", "--version"], capture_output=True, text=True, check=True).stdout
    return out.split()[-1].split(".")[0]


def start_bundled_postgres():
    for path, mode in ((PGDATA, 0o700), (PG_SOCKET_DIR, 0o755)):
        os.makedirs(path, exist_ok=True)
        os.chown(path, NONROOT_UID, NONROOT_GID)
        os.chmod(path, mode)

    version_file = os.path.join(PGDATA, "PG_VERSION")
    if os.path.exists(version_file):
        with open(version_file) as fh:
            data_major = fh.read().strip()
        if data_major != postgres_major():
            raise ConfigError(
                f"database in {PGDATA} was created by PostgreSQL {data_major}, "
                f"this add-on ships PostgreSQL {postgres_major()}: restore a backup or migrate it with pg_upgrade"
            )
    else:
        log("initialising bundled PostgreSQL database")
        run_as_nonroot(["initdb", "-D", PGDATA, "-U", PG_USER, "--auth=trust", "-E", "UTF8", "--no-instructions"])

    proc = as_nonroot([
        "postgres", "-D", PGDATA,
        "-c", "listen_addresses=127.0.0.1",
        "-c", f"unix_socket_directories={PG_SOCKET_DIR}",
    ])
    deadline = time.monotonic() + 60
    while subprocess.run(["pg_isready", "-q", "-h", "127.0.0.1", "-U", PG_USER]).returncode != 0:
        if proc.poll() is not None:
            raise ConfigError(f"bundled PostgreSQL exited during startup with code {proc.returncode}")
        if time.monotonic() > deadline:
            proc.terminate()
            raise ConfigError("bundled PostgreSQL did not become ready within 60s")
        time.sleep(0.5)

    exists = subprocess.run(
        ["psql", "-h", "127.0.0.1", "-U", PG_USER, "-d", "postgres", "-tAc",
         f"SELECT 1 FROM pg_database WHERE datname = '{PG_DB}'"],
        capture_output=True, text=True, check=True,
    ).stdout.strip()
    if exists != "1":
        subprocess.run(["createdb", "-h", "127.0.0.1", "-U", PG_USER, PG_DB], check=True)
    log("bundled PostgreSQL ready")
    return proc


def stop(proc, sig, name):
    if proc is None or proc.poll() is not None:
        return
    proc.send_signal(sig)
    try:
        proc.wait(timeout=STOP_TIMEOUT)
    except subprocess.TimeoutExpired:
        log(f"{name} did not stop within {STOP_TIMEOUT}s, killing it")
        proc.kill()
        proc.wait()


def supervise(litellm, postgres):
    stopping = []
    signal.signal(signal.SIGTERM, lambda *_: stopping.append(True))
    signal.signal(signal.SIGINT, lambda *_: stopping.append(True))

    while not stopping:
        if litellm.poll() is not None:
            log(f"LiteLLM exited with code {litellm.returncode}")
            break
        if postgres is not None and postgres.poll() is not None:
            log(f"bundled PostgreSQL exited with code {postgres.returncode}")
            break
        time.sleep(0.5)

    stop(litellm, signal.SIGTERM, "LiteLLM")
    # SIGINT is PostgreSQL's "fast" shutdown: rolls back open transactions and checkpoints.
    stop(postgres, signal.SIGINT, "PostgreSQL")
    return 0 if stopping else 1


def main():
    with open(OPTIONS_PATH) as fh:
        opts = json.load(fh)

    if not opts.get("master_key"):
        raise ConfigError("'master_key' is required: without it the API is open to your whole network")

    env = {e["name"]: e["value"] for e in opts.get("env_vars") or []}
    os.environ.update(env)
    os.environ["LITELLM_MASTER_KEY"] = opts["master_key"]
    os.environ["LITELLM_LOG"] = opts.get("log_level", "info").upper()
    os.environ["UI_USERNAME"] = opts.get("ui_username") or "admin"
    os.environ["UI_PASSWORD"] = opts.get("ui_password") or opts["master_key"]

    if os.path.isfile(USER_CONFIG_PATH):
        with open(USER_CONFIG_PATH) as fh:
            config_text = fh.read()
        log(f"using user config {USER_CONFIG_PATH}, add-on model options ignored")
    else:
        config = build_config(opts, env)
        config_text = yaml.safe_dump(config, sort_keys=False)
        log(f"{len(config.get('model_list', []))} model deployment(s) from options, more can be added in the UI")
    # LiteLLM runs as uid 65532 and may not be allowed to read the root-owned /config copy.
    with open(GENERATED_CONFIG_PATH, "w") as fh:
        fh.write(config_text)
    os.chown(GENERATED_CONFIG_PATH, NONROOT_UID, NONROOT_GID)
    os.chmod(GENERATED_CONFIG_PATH, 0o600)

    postgres = None
    if opts.get("database_url"):
        os.environ["DATABASE_URL"] = opts["database_url"]
        log("using external database from 'database_url'")
    else:
        postgres = start_bundled_postgres()
        os.environ["DATABASE_URL"] = BUNDLED_DB_URL

    log(f"starting LiteLLM as uid {NONROOT_UID} on port {PORT}")
    try:
        litellm = as_nonroot(
            [ENTRYPOINT, "--config", GENERATED_CONFIG_PATH, "--host", "0.0.0.0", "--port", PORT],
            env={**os.environ, "HOME": "/home/nonroot"},
        )
    except Exception:
        stop(postgres, signal.SIGINT, "PostgreSQL")
        raise
    return supervise(litellm, postgres)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except ConfigError as err:
        print(f"[litellm-addon] configuration error: {err}", file=sys.stderr, flush=True)
        sys.exit(1)
