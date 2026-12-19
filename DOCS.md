# LiteLLM

Self-hosted [LiteLLM](https://github.com/BerriAI/litellm) proxy: one OpenAI-compatible endpoint
(`http://<home-assistant>:4000/v1`) in front of any number of providers, with load balancing,
retries and fallbacks. Your provider keys stay on your Home Assistant box.

## Configuration

```yaml
master_key: sk-<long random string>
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
  - name: fast
    model: mistral/mistral-small-latest
fallbacks:
  - model: smart
    fallback_to: fast
routing_strategy: simple-shuffle
num_retries: 2
log_level: info
```

- `master_key`: required. Clients send it as `Authorization: Bearer <master_key>`.
- `env_vars`: provider credentials. LiteLLM reads the standard name of each provider
  (`OPENAI_API_KEY`, `ANTHROPIC_API_KEY`, `GEMINI_API_KEY`, `MISTRAL_API_KEY`, `OPENROUTER_API_KEY`...).
- `models`:
  - `name`: the model name clients ask for.
  - `model`: LiteLLM's `provider/model` id, see [providers](https://docs.litellm.ai/docs/providers).
  - `api_key_env` (optional): name of an `env_vars` entry to use as key, for two accounts on one provider.
  - `api_base` (optional): custom endpoint, e.g. a local Ollama `http://192.168.1.10:11434` with `model: ollama/llama3.2`.
  - Same `name` on several entries = load balanced between them using `routing_strategy`.
- `fallbacks`: when `model` fails after retries, try the comma-separated `fallback_to` models in order.

The add-on refuses to start, with the reason in its log, when `master_key` is empty, no model is
set, a fallback names an unknown model, or an `api_key_env` is missing from `env_vars`.

### Advanced: full LiteLLM config file

To use any LiteLLM feature not exposed above (caching, guardrails, per-model rate limits...), put a full
[LiteLLM config](https://docs.litellm.ai/docs/proxy/configs) at `/addon_configs/<repo-id>_litellm/config.yaml`
(visible through the Samba or File editor add-ons). When that file exists the `models`, `fallbacks`,
`routing_strategy` and `num_retries` options are ignored; `master_key` and `env_vars` still apply,
reference keys there as `os.environ/OPENAI_API_KEY`.

## Use it from Home Assistant

Add the **LiteLLM** integration (Home Assistant 2026.8+, Settings > Devices & services) with:

- URL: `http://<addon-hostname>:4000`, the hostname is shown on the add-on's Info page
  (`local-litellm` when installed as a local add-on).
- API key: your `master_key`.

Any other OpenAI-compatible client on your network can use `http://<home-assistant-ip>:4000/v1`.

## Limits

No database is configured, so per-user virtual keys, budgets and the admin UI are not available;
the master key is the only credential.
