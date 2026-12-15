FROM python:3.12-slim
ENV PYTHONUNBUFFERED=1 TZ=Europe/Luxembourg
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY sorter.py .
RUN useradd -u 1000 -m mailhub && mkdir -p /state && chown mailhub /state
USER mailhub
CMD ["python", "sorter.py"]
