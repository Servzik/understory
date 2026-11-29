FROM python:3.14.10-slim
RUN pip install --no-cache-dir "psycopg[binary]==3.3.9"
COPY dr.py /dr.py
ENTRYPOINT ["python", "/dr.py"]
