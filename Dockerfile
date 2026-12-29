FROM python:3.11-slim

RUN apt-get update && \
    apt-get install -y --no-install-recommends nginx && \
    rm -rf /var/lib/apt/lists/*

RUN pip install --no-cache-dir mlflow==3.19.0

WORKDIR /app

COPY mlflow.db .
COPY nginx.conf .
COPY start.sh .
COPY readonly_app.py .
RUN python readonly_app.py

RUN chmod 444 /app/mlflow.db

CMD ["sh", "/app/start.sh"]
