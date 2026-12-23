# Collector for the security metrics dashboard (MCO-75). Built on the homelab host by
# infra/metrics/compose.yml; not pushed anywhere.
FROM python:3.14-alpine@sha256:9d944bbbe74e157fd2489f44c5217fdf29c5edde90a11f1a99626570ae0ce193
COPY requirements.txt /app/requirements.txt
RUN pip install --no-cache-dir --require-hashes --only-binary=:all: -r /app/requirements.txt
COPY collect.py /app/collect.py
USER 10001:10001
HEALTHCHECK NONE
ENTRYPOINT ["python", "-I", "-u", "/app/collect.py"]
