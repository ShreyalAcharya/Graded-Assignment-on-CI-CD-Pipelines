# Student Registration System - production image
# Built by the CI/CD pipeline with:  docker build --build-arg APP_VERSION=<git sha> -t <repo>:<git sha> .
FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1

WORKDIR /app

# Install runtime dependencies first so this layer is cached between builds
COPY requirements.txt .
RUN pip install -r requirements.txt

# Application code (tests, pipeline files, secrets etc. are excluded by .dockerignore)
COPY app.py .
COPY templates/ templates/

# Run as an unprivileged user
RUN useradd --create-home --uid 10001 appuser
USER appuser

# Git commit SHA of this build; reported by /health so the pipeline can prove
# the newly deployed image is the one actually serving traffic
ARG APP_VERSION=dev
ENV APP_VERSION=${APP_VERSION}
LABEL org.opencontainers.image.title="student-registration-app" \
      org.opencontainers.image.revision="${APP_VERSION}"

EXPOSE 5000

# Docker-level health status (visible in `docker ps`); the pipeline does its own check too
HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
  CMD ["python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:5000/health', timeout=4)"]

# Production WSGI server instead of Flask's debug server (app.run(debug=True) is for local dev only)
CMD ["gunicorn", "--bind", "0.0.0.0:5000", "--workers", "2", "--threads", "4", "--timeout", "60", "--access-logfile", "-", "app:app"]
