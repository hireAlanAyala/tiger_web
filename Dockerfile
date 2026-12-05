# Tiger Web — production deployment image.
#
# For development, use the CLI natively: tiger-web dev src/
# This Dockerfile is for building container images for deployment only.
#
# Usage:
#   docker build -t myapp .
#   docker run -p 3000:3000 myapp

FROM debian:bookworm-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
    libsqlite3-0 \
    ca-certificates \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY . .

# NOT WORKING YET. What ships is the server `tiger-web build` leaves in
# the project (tigerweb/bin/tiger-web), and a TypeScript project also
# needs its sidecar started beside it. How the two are started together
# in production is the open item of step 10 in
# docs/plans/project-compile.md; this file is rewritten with it.

EXPOSE 3000
CMD ["./tigerweb/bin/tiger-web", "start"]
