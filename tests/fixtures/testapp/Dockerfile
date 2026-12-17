# A stand-in app for deploy_app_test.sh: "migrate" records itself in the
# database (or fails, when built with FAIL_MIGRATE=1), "serve" idles healthy.
FROM postgres:18-alpine
ARG RELEASE=dev
ARG FAIL_MIGRATE=0
ENV RELEASE=$RELEASE FAIL_MIGRATE=$FAIL_MIGRATE
COPY entry.sh /entry.sh
ENTRYPOINT ["/entry.sh"]
HEALTHCHECK --interval=1s --timeout=2s --retries=30 CMD test -f /tmp/ready
