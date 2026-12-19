# Home Assistant LiteLLM add-on

A Home Assistant add-on that runs a [LiteLLM](https://github.com/BerriAI/litellm) proxy: one
OpenAI-compatible endpoint routing requests to multiple LLM providers, with load balancing, fallbacks,
per-provider budgets, rate limits and LiteLLM's admin UI (PostgreSQL bundled).
Configuration and usage: [DOCS.md](DOCS.md).

## Install

Settings > Add-ons > Add-on store > ⋮ > Repositories, add `https://github.com/Rbillon59/home-assistant-addons`,
then install **LiteLLM**.

## Test

`tests/run.sh` builds the add-on image and checks, against fake upstream providers: auth, model
listing, routing, load balancing, fallback, provider budgets, virtual key rate limits, admin UI login,
persistence across restarts, clean shutdown, external database, and refusal to start on invalid options. Needs Docker.
