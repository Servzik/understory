# An old Python base with an old `requests` installed by pip: metadata (dist-info) is present.
FROM python:3.9.0-slim
RUN pip install --no-cache-dir requests==2.19.1
CMD ["python", "-c", "import requests; print(requests.__version__)"]
