# LiteLLM

Self-hosted [LiteLLM](https://github.com/BerriAI/litellm) proxy: one OpenAI-compatible endpoint
(`http://<home-assistant>:4000/v1`) in front of any number of providers, with load balancing,
retries, fallbacks, budgets and rate limits, plus LiteLLM's admin UI. A PostgreSQL database is bundled
in the add-on; your provider keys and usage data stay on your Home Assistant box.

## Admin UI

Open it with **Open Web UI** on the add-on page, or at `http://<home-assistant-ip>:4000/ui`.
Log in with `ui_username` and `ui_password`.

From the UI you can add models and provider credentials, create virtual keys (one per client, e.g.
one for Home Assistant, one for your laptop) with their own budget, reset period and rate limits, set
team and user budgets, and see spend per key, model and provider. Everything created there is stored
in the database and survives restarts and updates.

## Configuration

Everything below is optional: models can be declared here, in the UI, or both.

On first start, an empty `master_key` or `ui_password` is replaced by a strong random value, saved
back into this Configuration tab (reveal it with the eye icon). Set your own value there to change it.

```yaml
master_key: sk-<long random string>
ui_username: admin
ui_password: <password for the admin UI>
env_vars:
  - name: OPENAI_API_KEY
    value: sk-...
  - name: ANTHROPIC_API_KEY
    value: sk-ant-...
  - name: MISTRAL_API_KEY
    value: ...
models:
  - name: smart
    model: anthropic/claude-sonnet-5-5
  - name: fast
    model: openai/gpt-5-mini
    rpm: 60
  - name: fast
    model: mistral/mistral-small-latest
fallbacks:
  - model: smart
    fallback_to: fast
provider_budgets:
  - provider: openai
    budget_usd: 5
    period: 1d
  - provider: anthropic
    budget_usd: 30
    period: 1mo
routing_strategy: simple-shuffle
num_retries: 2
log_level: info
```

- `master_key`: admin credential, generated if empty. Clients may send it as
  `Authorization: Bearer <master_key>`, but prefer a virtual key per client created in the UI.
- `ui_username` / `ui_password`: admin UI login, password generated if empty.
- `database_url` (optional): use an external PostgreSQL (`postgresql://user:password@host:5432/db`)
  instead of the bundled one.
- `env_vars`: provider credentials. LiteLLM reads the standard name of each provider
  (`OPENAI_API_KEY`, `ANTHROPIC_API_KEY`, `GEMINI_API_KEY`, `MISTRAL_API_KEY`, `OPENROUTER_API_KEY`...).
- `models`:
  - `name`: the model name clients ask for.
  - `model`: LiteLLM's `provider/model` id, see [providers](https://docs.litellm.ai/docs/providers).
  - `api_key_env` (optional): name of an `env_vars` entry to use as key, for two accounts on one provider.
  - `api_base` (optional): custom endpoint, e.g. a local Ollama `http://192.168.1.10:11434` with `model: ollama/llama3.2`.
  - `rpm` / `tpm` (optional): requests / tokens per minute allowed on this deployment.
  - Same `name` on several entries = load balanced between them using `routing_strategy`.
- `fallbacks`: when `model` fails after retries, try the comma-separated `fallback_to` models in order.
- `provider_budgets`: spend cap per provider (`openai`, `anthropic`, `mistral`, `openrouter`...) over a
  `period` (`30m`, `12h`, `1d`, `1w`, `1mo`...). Once reached, requests to that provider get HTTP 429
  until the period resets; a fallback to another provider still answers.

The add-on refuses to start, with the reason in its log, when a fallback names an unknown model or an
`api_key_env` is missing from `env_vars`.

### Advanced: full LiteLLM config file

To use any LiteLLM feature not exposed above (caching, guardrails...), put a full
[LiteLLM config](https://docs.litellm.ai/docs/proxy/configs) at `/addon_configs/<repo-id>_litellm/config.yaml`
(visible through the Samba or File editor add-ons). When that file exists the `models`, `fallbacks`,
`provider_budgets`, `routing_strategy` and `num_retries` options are ignored; `master_key`, the UI
login, the database and `env_vars` still apply, reference keys there as `os.environ/OPENAI_API_KEY`.

## Use it from Home Assistant

Add the **LiteLLM** integration (Home Assistant 2026.8+, Settings > Devices & services) with:

- URL: `http://<addon-hostname>:4000`, the hostname is shown on the add-on's Info page.
- API key: a virtual key created in the UI for Home Assistant (or the `master_key`).

Any other OpenAI-compatible client on your network can use `http://<home-assistant-ip>:4000/v1`.

## Backups

The add-on is stopped while Home Assistant backs it up (cold backup), so the bundled database is
always copied in a consistent state. The LLM endpoint is unavailable for the duration of the backup.
