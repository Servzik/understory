# The same `requests` code copied in without its packaging metadata (*.dist-info deleted), the way
# vendored or hand-copied code often arrives. The code still imports and runs.
FROM python:3.9.0-slim
RUN pip install --no-cache-dir --target /app/vendor requests==2.19.1 \
 && rm -rf /app/vendor/*.dist-info
ENV PYTHONPATH=/app/vendor
CMD ["python", "-c", "import requests; print(requests.__version__)"]
