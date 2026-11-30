#!/usr/bin/env bash
# Uploads dist/frontend/browser to S3, invalidates the CloudFront cache, and
# checks that the live site serves index.html with Cache-Control: no-cache and
# every script it loads as JavaScript.
#
#   DISTRIBUTION_ID=<CloudFront distribution ID> frontend/scripts/deploy.sh
#
# Files from earlier builds are never deleted from S3. An old index.html can
# stay in CloudFront or in a browser for a while, and if the JavaScript it
# points to is gone, S3's 403 is turned into the 200 of `/` and the browser
# gets HTML instead of JavaScript. For the same reason index.html is replaced
# only after the new JavaScript is uploaded.
set -euo pipefail

bucket=s3://bookmarklet-link-frontend
site_url=https://bookmarklet.link
dist=dist/frontend/browser

cd "$(dirname "$0")/.."

if [[ -z "${DISTRIBUTION_ID:-}" ]]; then
  echo "DISTRIBUTION_ID is not set" >&2
  exit 1
fi
if [[ ! -f "$dist/index.html" ]]; then
  echo "$dist/index.html not found; run npm run build first" >&2
  exit 1
fi

aws s3 sync "$dist" "$bucket" --exclude index.html
aws s3 cp "$dist/index.html" "$bucket/index.html" --cache-control no-cache

invalidation_id=$(aws cloudfront create-invalidation --distribution-id "$DISTRIBUTION_ID" \
  --paths '/*' --query Invalidation.Id --output text)
if [[ -z "$invalidation_id" || "$invalidation_id" == None ]]; then
  echo "could not read the invalidation id" >&2
  exit 1
fi
aws cloudfront wait invalidation-completed --distribution-id "$DISTRIBUTION_ID" --id "$invalidation_id"

# index.html must be served with no-cache, and every script it loads must come back as JavaScript.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
curl -fsS -D "$tmp/headers" -o "$tmp/index.html" "$site_url/"
if ! grep -iq '^cache-control: *no-cache' "$tmp/headers"; then
  echo "$site_url/ is not served with cache-control: no-cache" >&2
  exit 1
fi

scripts=$(grep -o '<script src="[^"]*"' "$tmp/index.html" | sed 's/<script src="//; s/"$//' || true)
if [[ -z "$scripts" ]]; then
  echo "no script found in $site_url/" >&2
  exit 1
fi
for src in $scripts; do
  result=$(curl -sS -o /dev/null -w '%{http_code} %{content_type}' "$site_url/$src")
  if [[ "$result" != "200 "*javascript* ]]; then
    echo "$site_url/$src returned $result" >&2
    exit 1
  fi
  echo "ok $site_url/$src ($result)"
done
