FROM ghcr.io/berriai/litellm:v1.114.2

# Supervisor writes /data/options.json as root; the image's default uid 65532 may not read it.
USER root

COPY run.py /opt/addon/run.py

ENTRYPOINT ["/app/.venv/bin/python", "/opt/addon/run.py"]
