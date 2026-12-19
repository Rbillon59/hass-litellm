import json
import os
import sys

import yaml

OPTIONS_PATH = os.environ.get("ADDON_OPTIONS_PATH", "/data/options.json")
USER_CONFIG_PATH = os.environ.get("ADDON_USER_CONFIG_PATH", "/config/config.yaml")
GENERATED_CONFIG_PATH = "/tmp/litellm-config.yaml"
ENTRYPOINT = "/app/docker-entrypoint.sh"
PORT = "4000"


class ConfigError(Exception):
    pass


def build_config(opts, env):
    models = opts.get("models") or []
    if not models:
        raise ConfigError(
            "no model configured: add at least one entry to 'models', "
            f"or provide a full LiteLLM config at {USER_CONFIG_PATH}"
        )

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
        if m.get("api_base"):
            params["api_base"] = m["api_base"]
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

    return {"model_list": model_list, "router_settings": router_settings}


def main():
    with open(OPTIONS_PATH) as fh:
        opts = json.load(fh)

    if not opts.get("master_key"):
        raise ConfigError("'master_key' is required: without it the API is open to your whole network")

    env = {e["name"]: e["value"] for e in opts.get("env_vars") or []}
    os.environ.update(env)
    os.environ["LITELLM_MASTER_KEY"] = opts["master_key"]
    os.environ["LITELLM_LOG"] = opts.get("log_level", "info").upper()

    if os.path.isfile(USER_CONFIG_PATH):
        config_path = USER_CONFIG_PATH
        print(f"[litellm-addon] using user config {config_path}, add-on model options ignored", flush=True)
    else:
        config = build_config(opts, env)
        with open(GENERATED_CONFIG_PATH, "w") as fh:
            yaml.safe_dump(config, fh, sort_keys=False)
        config_path = GENERATED_CONFIG_PATH
        print(f"[litellm-addon] {len(config['model_list'])} model deployment(s) configured", flush=True)

    os.execv(ENTRYPOINT, [ENTRYPOINT, "--config", config_path, "--host", "0.0.0.0", "--port", PORT])


if __name__ == "__main__":
    try:
        main()
    except ConfigError as err:
        print(f"[litellm-addon] configuration error: {err}", file=sys.stderr, flush=True)
        sys.exit(1)
