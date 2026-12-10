#!/usr/bin/env bash
# Starts the Docker daemon for a build if it isn't running, and stops it again after.
#   ensure-docker.sh         make sure Docker is up, starting it if needed, and wait until it
#                            answers. Prints "started" on stdout when it had to start it, so
#                            the caller knows to stop it afterwards (Docker that was already
#                            running is left alone). Exit 1 if it isn't installed or didn't
#                            come up within DOCKER_START_TIMEOUT seconds (default 180).
#   ensure-docker.sh --stop  stop Docker (Docker Desktop on macOS; docker.service or Docker
#                            Desktop on Linux), unless other containers are running.
# macOS: Docker Desktop. Linux: docker.service (sudo without a password prompt) or Docker Desktop.
set -u
# Docker Desktop puts the docker CLI on PATH as it starts; look in its usual places too.
PATH="$PATH:/usr/local/bin:/Applications/Docker.app/Contents/Resources/bin:$HOME/.docker/bin"
docker_up() { command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; }

if [ "${1:-}" = --stop ]; then
  # Something else started meanwhile (another build, a test broker): leave Docker to it.
  if docker_up && [ -n "$(docker ps -q 2>/dev/null)" ]; then
    echo "Other containers are running; leaving Docker open." >&2
    exit 0
  fi
  echo "Stopping Docker (it was started for this build)..." >&2
  case "$(uname -s)" in
    Darwin)
      docker desktop stop >/dev/null 2>&1 || osascript -e 'quit app "Docker"' >/dev/null 2>&1 ||
        osascript -e 'quit app "Docker Desktop"' >/dev/null 2>&1 ;;
    Linux)
      systemctl --user stop docker-desktop 2>/dev/null
      if systemctl is-active --quiet docker 2>/dev/null; then   # the socket would start it again
        systemctl stop docker docker.socket 2>/dev/null || sudo -n systemctl stop docker docker.socket 2>/dev/null
      fi ;;
  esac
  waited=0
  while docker_up && [ "$waited" -lt 60 ]; do sleep 2; waited=$((waited + 2)); done
  if docker_up; then echo "Docker is still running; stop it yourself." >&2; exit 1; fi
  echo "Docker is stopped." >&2
  exit 0
fi

docker_up && exit 0

started=""
case "$(uname -s)" in
  Darwin)
    if open -g -a Docker 2>/dev/null; then started="Docker Desktop"; fi ;;
  Linux)
    if command -v systemctl >/dev/null 2>&1; then
      if systemctl list-unit-files docker.service >/dev/null 2>&1 &&
         { systemctl start docker 2>/dev/null || sudo -n systemctl start docker 2>/dev/null; }; then
        started="docker.service"
      elif systemctl --user start docker-desktop 2>/dev/null; then
        started="Docker Desktop"
      fi
    fi ;;
esac
if [ -z "$started" ]; then
  echo "Docker isn't running and couldn't be started: install or start it yourself." >&2
  exit 1
fi

limit="${DOCKER_START_TIMEOUT:-180}"; waited=0
echo "Docker wasn't running: starting $started (up to ${limit}s)..." >&2
until docker_up; do
  if [ "$waited" -ge "$limit" ]; then
    echo "Docker didn't come up within ${limit}s." >&2
    exit 1
  fi
  sleep 3; waited=$((waited + 3))
done
echo "Docker is up (${waited}s)." >&2
echo started
