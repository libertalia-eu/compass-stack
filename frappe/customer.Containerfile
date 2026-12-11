# syntax=docker/dockerfile:1
# check=skip=InvalidDefaultArgInFrom
# The customer image (COMPASS REQ-111): the product image of the release plus the own apps of one customer, added with
# `bench get-app` in one layer. frappe/customer-image.sh builds it; the build context holds only apps.json (the own apps).
# The token for private repositories is a BuildKit secret: git gets it as an HTTP header through the environment of this one
# RUN, so it is in no layer, no build argument and no remote URL; the .git folders are removed as in the product image.
ARG PRODUCT_IMAGE
FROM ${PRODUCT_IMAGE}

USER frappe
WORKDIR /home/frappe/frappe-bench
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# bench build writes into sites/assets; the product image keeps its assets in ./assets (sites is a volume), so link them for the build.
# customer-apps.txt names the own apps, so frappe/setup-sites.sh installs them after the product apps.
RUN --mount=type=bind,source=apps.json,target=/tmp/customer-apps.json \
    --mount=type=secret,id=git_token,uid=1000,required=false \
  set -eu; \
  if [ -s /run/secrets/git_token ]; then \
    export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.extraHeader \
      GIT_CONFIG_VALUE_0="Authorization: Basic $(printf 'x-access-token:%s' "$(cat /run/secrets/git_token)" | base64 -w0)"; \
  fi; \
  ls -1 apps >/tmp/product-apps.txt; \
  ln -s ../assets sites/assets; \
  jq -r '.[] | .url + " " + .branch' /tmp/customer-apps.json | while read -r url branch; do \
    bench get-app --branch "$branch" "$url"; \
  done; \
  rm sites/assets; \
  ls -1 apps | grep -vxFf /tmp/product-apps.txt >customer-apps.txt; \
  while read -r app; do rm -rf "apps/$app/.git"; chmod -R g=u "apps/$app"; done <customer-apps.txt
