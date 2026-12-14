#! /bin/bash
# exit when any command fails
set -e

# Wait some time before running tests...
sleep 10

# Test auth. /auth answers only nginx-rtmp's own on_publish callback (127.0.0.1);
# asked from this container it must refuse, whatever the token.
for token in "${RTMP_AUTH_TOKEN}" "thisWillFail"; do
  AUTH_URL="${RTMP_AUTH_URL}?name=stream1&token=${token}"
  echo "Running direct AUTH test (must be refused): ${RTMP_AUTH_URL}?name=stream1&token=..."
  status_code=$(curl --write-out %{http_code} --silent --output /dev/null "${AUTH_URL}")
  if [[ "$status_code" -ne 403 ]] ; then
    echo "Direct auth test was unsuccessful: /auth answered $status_code to another host, expected 403"
    exit 1
  fi
done

echo "Direct AUTH test passed!"

echo "Testing media streaming"

ffmpeg -y -stream_loop -1 -i test.wav -f lavfi -i "testsrc2=size=640x360:rate=25" -af "channelmap=channel_layout=hexadecagonal" -c:v libx264 -g 25 -c:a aac -ac 16 -b:a 2048k -f flv "rtmp://nginx-rtmp:1935/live/stream1?token=${RTMP_AUTH_TOKEN}" &
sleep 30
echo "Testing HTTP"
curl --fail http://nginx-rtmp:80/dash/stream1.mpd
sleep 5
# only test SSL if it is enabled
if [ "$SSL_ENABLED" = true ] ; then
	echo "Testing HTTPS"
	curl --fail -k https://nginx-rtmp:443/dash/stream1.mpd
fi

# The token is checked where it matters, at publish. The same short publish is sent twice and only the
# token differs: with the right one it must go through, with a wrong one nginx-rtmp must refuse it. The
# first run is the control, so the refusal cannot be a broken ffmpeg or an unreachable server. (A
# manifest check would prove nothing: /dash serves every <name>.mpd from the one output manifest.)
publish_check() {
  timeout 30 ffmpeg -nostdin -loglevel error -f lavfi -i "testsrc2=size=320x180:rate=25" -t 8 -c:v libx264 -g 25 -f flv "rtmp://nginx-rtmp:1935/live/check?token=$1"
}
echo "Running AUTH control (a publish with the right token must go through)"
if ! publish_check "${RTMP_AUTH_TOKEN}"; then
  echo "Auth control was unsuccessful: the publish with the right token failed. Exiting"
  exit 1
fi
echo "Running fake AUTH test (a publish with a wrong token must be refused)"
if publish_check "thisWillFail"; then
  echo "Fake auth test was not successful: the publish with a wrong token was accepted. Exiting"
  exit 1
fi

echo "AUTH test passed!"
