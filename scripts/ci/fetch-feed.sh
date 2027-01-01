#!/bin/bash
# fetch-feed.sh <url> <file>: a published update feed, to fold a new build into.
# 404: there is none, no file, exit 0. Anything else that is no answer is tried again and then fails: with an empty
# feed the merge would drop the other channel's item for everybody who polls it.
# FETCH_FEED_WAIT: seconds of the first wait (each later one is longer by as much), for the test.
set -u
url=$1 out=$2 wait=${FETCH_FEED_WAIT:-15}
for try in 1 2 3 4 5; do
  rm -f "$out"
  code=$(curl -sSL --connect-timeout 20 --max-time 120 -o "$out" -w '%{http_code}' "$url") && [ "$code" = 200 ] && [ -s "$out" ] && exit 0
  rm -f "$out"
  if [ "$code" = 404 ]; then echo "No feed at $url"; exit 0; fi
  echo "Try $try of 5 for $url: answer $code"
  [ "$try" -lt 5 ] && sleep $((try * wait))
done
echo "::error::The published feed could not be fetched, so nothing is published: $url"
exit 1
