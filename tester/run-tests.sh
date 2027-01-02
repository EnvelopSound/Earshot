#! /bin/bash
# exit when any command fails
set -e

# Wait some time before running tests...
sleep 10

# Test auth. nginx's built-in /auth answers only nginx-rtmp's own on_publish callback (127.0.0.1);
# asked from this container it must refuse, whatever the token. The URL is fixed here: RTMP_AUTH_URL
# may point at a custom authentication service, which answers on its own terms.
BUILTIN_AUTH_URL="http://nginx-rtmp:80/auth"
for token in "${RTMP_AUTH_TOKEN}" "thisWillFail"; do
  echo "Running direct AUTH test (must be refused): ${BUILTIN_AUTH_URL}?name=stream1&token=..."
  status_code=$(curl --write-out %{http_code} --silent --output /dev/null "${BUILTIN_AUTH_URL}?name=stream1&token=${token}")
  if [[ "$status_code" -ne 403 ]] ; then
    echo "Direct auth test was unsuccessful: /auth answered $status_code to another host, expected 403"
    exit 1
  fi
done

echo "Direct AUTH test passed!"

echo "Testing media streaming"

ffmpeg -y -stream_loop -1 -i test.wav -f lavfi -i "testsrc2=size=640x360:rate=25" -af "channelmap=channel_layout=hexadecagonal" -c:v libx264 -g 25 -c:a aac -ac 16 -b:a 2048k -f flv "rtmp://nginx-rtmp:1935/live/stream1?token=${RTMP_AUTH_TOKEN}" &
publisher=$!
sleep 30
echo "Testing HTTP"
curl --fail http://nginx-rtmp:80/dash/stream1.mpd
sleep 5
# only test SSL if it is enabled
if [ "$SSL_ENABLED" = true ] ; then
	echo "Testing HTTPS"
	curl --fail -k https://nginx-rtmp:443/dash/stream1.mpd
fi

# The token is checked where it matters, at publish. The streaming test's publisher is stopped first,
# so the checks can use stream1, the stream key the README asks custom-auth users to provide a token for.
kill "$publisher"
wait "$publisher" 2>/dev/null || true
sleep 3

# The transcoder must end with its publisher and leave a static manifest. A dynamic one tells players
# that more segments are coming.
echo "Testing the end of the stream"
for _ in $(seq 10); do
  manifest=$(curl --fail --silent http://nginx-rtmp:80/dash/stream1.mpd)
  if [[ "$manifest" == *'type="static"'* ]]; then break; fi
  sleep 1
done
if [[ "$manifest" != *'type="static"'* ]]; then
  echo "The manifest is still not static 10 s after the publisher stopped. Exiting"
  exit 1
fi

# The same short publish is sent twice and only the token differs: with the right one it must go
# through, with a wrong one nginx-rtmp must refuse it. ffmpeg's log tells the cases apart: a refused
# publish gets as far as "Sending publish command" and then loses the connection without
# "UnPublishing stream"; a transport failure never reaches the publish command. The timeout sends
# SIGKILL, which ffmpeg cannot catch: BusyBox's timeout (this image) returns the command's own status,
# and a caught SIGTERM would let a stalled publish exit like a refused one. A kill exits 137.
# (A manifest check would prove nothing: /dash serves every <name>.mpd from the one output manifest.)
publish_check() {
  set +e
  timeout -s KILL 30 ffmpeg -nostdin -loglevel debug -f lavfi -i "testsrc2=size=320x180:rate=25" -t 8 -c:v libx264 -g 25 -f flv "rtmp://nginx-rtmp:1935/live/stream1?token=$1" > /tmp/publish.log 2>&1
  publish_status=$?
  set -e
}
show_log() { grep -E "^\[rtmp|error|Error" /tmp/publish.log | tail -n 8; }

echo "Running AUTH control (a publish with the right token must go through)"
publish_check "${RTMP_AUTH_TOKEN}"
if [[ "$publish_status" -ne 0 ]] || ! grep -q "UnPublishing stream" /tmp/publish.log; then
  echo "Auth control was unsuccessful: the publish with the right token failed (exit $publish_status). Exiting"
  show_log
  exit 1
fi

echo "Running fake AUTH test (a publish with a wrong token must be refused)"
publish_check "thisWillFail"
if [[ "$publish_status" -eq 0 ]] || grep -q "UnPublishing stream" /tmp/publish.log; then
  echo "Fake auth test was not successful: the publish with a wrong token was accepted. Exiting"
  exit 1
fi
if [[ "$publish_status" -eq 124 || "$publish_status" -ge 128 ]] || ! grep -q "Sending publish command" /tmp/publish.log; then
  echo "Fake auth test was inconclusive: the publish failed or timed out (exit $publish_status) before nginx-rtmp answered it. Exiting"
  show_log
  exit 1
fi

echo "AUTH test passed!"
