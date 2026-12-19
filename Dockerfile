FROM ghcr.io/berriai/litellm:v1.114.2

# Supervisor writes /data/options.json as root; run.py drops Postgres and LiteLLM to uid 65532 itself.
USER root

RUN apk add --no-cache postgresql-18 postgresql-18-client

COPY run.py /opt/addon/run.py

ENTRYPOINT ["/app/.venv/bin/python", "/opt/addon/run.py"]
