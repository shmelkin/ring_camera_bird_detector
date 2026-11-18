FROM python:3.12-alpine
RUN pip install --no-cache-dir paho-mqtt==2.1.0
WORKDIR /app
COPY notify.py .
USER nobody
CMD ["python", "-u", "notify.py"]
