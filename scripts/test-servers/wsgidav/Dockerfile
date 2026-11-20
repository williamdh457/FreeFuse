FROM python:3.12-alpine
RUN pip install --no-cache-dir "wsgidav>=4.3" cheroot
EXPOSE 8080
ENTRYPOINT ["wsgidav", "--config", "/config/wsgidav.yaml"]
