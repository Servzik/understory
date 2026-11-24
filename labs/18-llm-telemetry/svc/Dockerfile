FROM python:3.14.10-slim
RUN pip install --no-cache-dir opentelemetry-api==1.45.2 opentelemetry-sdk==1.45.2 opentelemetry-exporter-otlp-proto-http==1.45.2 \
    && pip list 2>/dev/null | grep -i opentelemetry > /otel-versions.txt
COPY svc.py /svc.py
ENV PYTHONUNBUFFERED=1
EXPOSE 8000
CMD ["python", "/svc.py"]
