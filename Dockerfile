# Docker build -t ronjohn4/rjc .

FROM python:3.12-slim

WORKDIR /app

COPY requirements.txt .
RUN python -m pip install --upgrade pip && pip install -r requirements.txt && pip install gunicorn

COPY . .

# SQLite lives on a volume mounted here (see deploy/apps/rjc/runtime.env.example)
RUN mkdir -p /data

EXPOSE 5030

ENV APP_NAME="RJC"

# TLS and host routing are handled by the droplet's edge nginx. Only that
# container can reach this port, so trusting its X-Forwarded-* headers is safe.
CMD ["gunicorn", "--bind", "0.0.0.0:5030", "--workers", "1", "--forwarded-allow-ips", "*", "--access-logfile", "-", "wsgi:app"]
