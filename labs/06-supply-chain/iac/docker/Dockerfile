# Deliberately weak Dockerfile for the Checkov exercise:
# a mutable base tag, no non-root user, no HEALTHCHECK, and a secret passed as an ARG.
FROM python:latest
ARG API_TOKEN
WORKDIR /app
COPY . .
RUN pip install -r requirements.txt
CMD ["python", "app.py"]
