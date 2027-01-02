#!/bin/bash
# Checks that no publish token is in the logs of nginx-rtmp: not in the
# container log, and not in a log file inside the container. Run it from the
# repository root after the tester has finished (docker compose up).
set -euo pipefail

logs=$(mktemp -d)
failing=""
cleanup() {
  if [ -n "$failing" ]; then docker rm -f "$failing" > /dev/null; fi
  rm -rf "$logs"
}
trap cleanup EXIT

# A failed copy ends the script, so a log that was not read never passes.
collect_logs() {
  docker logs "$1" > "$logs/$2.log" 2>&1
  docker cp "$1:/usr/local/nginx/logs" "$logs/$2-files" > /dev/null
}

# expect <file> <status> <what it means>
expect() {
  if ! grep -Eq "\"GET /route_to_auth HTTP/[0-9.]+\" $2 " "$logs/$1"; then
    echo "No publish callback with status $2 ($3) in the container log"
    exit 1
  fi
}

# 1. The tester's own publishes. It sends one with the token "thisWillFail".
collect_logs "$(docker compose ps -aq nginx-rtmp)" tester
expect tester.log 401 "wrong token"

# 2. The callbacks that nginx itself fails. Nothing listens at this
# authentication URL, and the last requests come faster than limit_req allows
# for one sender (addr, which nginx-rtmp adds to the callback).
failing=$(docker compose run -d -e RTMP_AUTH_URL=http://127.0.0.1:9/auth nginx-rtmp)
for _ in $(seq 60); do
  if docker exec "$failing" wget -q -O /dev/null http://127.0.0.1:80/ 2> /dev/null; then break; fi
  sleep 1
done
docker exec "$failing" sh -c 'for i in 1 2 3 4 5 6 7 8; do
  wget -q -O /dev/null "http://127.0.0.1:80/route_to_auth?name=stream1&addr=192.0.2.1&token=thisWillFail" 2> /dev/null
done; true'
sleep 1
collect_logs "$failing" failing
expect failing.log 502 "authentication service does not answer"
expect failing.log 401 "refused by limit_req"

found=0
grep -rn thisWillFail "$logs" || found=$?
case $found in
  0) echo "A publish token reached the logs"; exit 1 ;;
  1) echo "No publish token in the logs" ;;
  *) echo "The logs could not be searched"; exit 1 ;;
esac
