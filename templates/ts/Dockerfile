# Runs this project: its server, and the sidecar the server starts.
#
# The image holds a project that is already built. On the machine that
# builds the image:
#
#   npm install
#   tiger-web build src/
#   docker build -t myapp .
#   docker run -p 3000:3000 -v myapp-data:/data -e SECRET_KEY=<32 bytes> \
#       --security-opt seccomp=unconfined myapp
#
# The server does its network I/O through io_uring, which the default
# seccomp profile of Docker and Podman does not let a container use.
# Without the option above the server says so and exits. (A profile
# that allows io_uring_setup, io_uring_enter and io_uring_register is
# the narrower way to say the same.)
#
# The server is compiled for the machine that builds it, so build where
# the CPU is the same kind as where the container runs, and on Linux
# with glibc (this image is Debian).
#
# The database and its write-ahead log are in /data: keep that on a
# volume. Shared memory between the server and the sidecar takes about
# 11 MB of /dev/shm (a container has 64 MB unless told otherwise).

FROM node:22-bookworm-slim

WORKDIR /app
COPY . .

EXPOSE 3000

# The server has no shutdown to run: it is stopped by killing it, and
# what it had acknowledged is on disk. Say so, or `docker stop` waits
# ten seconds before doing the same.
STOPSIGNAL SIGKILL

# Create the tables if this is a new database (schema.sql is written to
# be applied again, as `tiger-web dev` does on every start), then
# become the server. The server runs the command after `--` as its
# sidecar, restarts it if it dies, and tells it where to attach
# through SHM and SOCK. The command must become node itself (`exec`,
# no npx): the server pairs only the process it started.
CMD ["sh", "-c", "./tigerweb/bin/tiger-web schema --db=/data/app.db apply schema.sql && exec ./tigerweb/bin/tiger-web start --port=3000 --db=/data/app.db -- sh -c 'exec node --import tsx node_modules/tigerweb-node/src/bin/tigerweb-sidecar.ts \"$SHM\" \"$SOCK\"'"]
