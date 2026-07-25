# NVIDIA Command Center — dashboard image.
#
# The app is a single stdlib-only Python file, so there is nothing to compile
# and no dependency layer to cache. The only non-Python runtime requirement is
# an ssh client: every node/switch metric comes from a read-only SSH command.
#
# SSH private-key ownership: openssh refuses an identity file that is neither
# root-owned nor owned by the calling uid. The container runs as APP_UID, so
# either build with APP_UID/APP_GID matching whoever owns the key on the host,
# or chown the mounted key to root:root 0600. See .env.example.

FROM python:3.13-slim-bookworm

ARG APP_UID=10001
ARG APP_GID=10001

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    CONFIG=/app/config.json \
    APP_PORT=8890

RUN apt-get update \
 && apt-get install -y --no-install-recommends openssh-client \
 && rm -rf /var/lib/apt/lists/*

# /data holds the token store and known_hosts. It is created here (owned by the
# app user) so a fresh named volume mounted over it inherits that ownership.
RUN groupadd -g "${APP_GID}" nvcc \
 && useradd -u "${APP_UID}" -g "${APP_GID}" -m -d /home/nvcc -s /usr/sbin/nologin nvcc \
 && mkdir -p /app /data /home/nvcc/.ssh \
 && chown -R nvcc:nvcc /app /data /home/nvcc \
 && chmod 700 /home/nvcc/.ssh

WORKDIR /app
COPY --chown=nvcc:nvcc server.py ./

USER nvcc
EXPOSE 8890

# The listening port comes from config.json (server.port); APP_PORT mirrors it
# so the healthcheck knows where to look. Keep the two in sync.
HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
  CMD ["python3", "-c", "import os,sys,urllib.request; p=os.environ.get('APP_PORT','8890'); sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:'+p+'/healthz', timeout=4).status == 200 else 1)"]

CMD ["python3", "server.py"]
