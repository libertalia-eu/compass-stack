#!/usr/bin/env bash
# Builds the customer image (COMPASS REQ-111): the product image of this release plus the own apps of one customer, and pushes
# it to the registry of the customer. Runs on the operator Mac; needs bash, jq and Docker with buildx.
#
#   frappe/customer-image.sh <customer-image.json>         build and push; without own apps build nothing
#   frappe/customer-image.sh --ref <customer-image.json>   print the image the customer system runs, build nothing
#
# <customer-image.json> lives in the customer repository and holds no secret:
#   { "customer": "acme", "registry": "registry.example.com/acme",
#     "apps": [ { "url": "https://github.com/acme/acme_app", "branch": "v1.2.0" } ] }
# "apps" has the format of frappe/apps.json; "branch" is a tag, branch or commit. Without own apps ("apps" empty or missing)
# the customer runs the product image unchanged.
# The image is <registry>/compass-frappe:<release>-<customer>-<hash>: the release of this checkout, the customer, and 12 hex
# digits over the apps and the product image, so a new app version or product image gets a new tag.
#
# Environment:
#   COMPASS_GIT_TOKEN        token with read access to the private app repositories; git sends it as HTTP basic auth (user
#                            x-access-token, works for GitHub and Forgejo). It reaches the build only as a BuildKit secret.
#   COMPASS_PRODUCT_IMAGE    the product image (default: ghcr.io/libertalia-eu/compass-frappe:<tag of ci/frappe-image-tag.sh>)
#   COMPASS_RELEASE          the release name in the tag (default: git describe of this checkout)
# Log in to both registries first (docker login ghcr.io, docker login <registry of the customer>).
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
die() { echo "ERROR: $*" >&2; exit 1; }

ref_only=""
[ "${1:-}" != --ref ] || { ref_only=1; shift; }
file="${1:?usage: $0 [--ref] <customer-image.json>}"
[ -f "$file" ] || die "no such file: $file"
jq -e 'type == "object"' "$file" >/dev/null 2>&1 || die "$file: not a JSON object"

customer="$(jq -r '.customer // ""' "$file")"
registry="$(jq -r '.registry // ""' "$file")"
apps="$(jq -cS '.apps // []' "$file")"
[[ "$customer" =~ ^[a-z0-9][a-z0-9-]{0,39}$ ]] || die "$file: customer must be lower case letters, digits and hyphens (got '$customer')"
[[ "$registry" =~ ^[a-z0-9.-]+(:[0-9]+)?(/[a-z0-9._-]+)*$ ]] || die "$file: registry must be a host with an optional path, without https:// (got '$registry')"
jq -e 'type == "array" and all(.[]; type == "object" and (.url | type == "string") and (.branch | type == "string"))' <<<"$apps" >/dev/null ||
  die "$file: apps must be a list of {\"url\": ..., \"branch\": ...}"
# The token never goes into the customer repository (REQ-111): refuse a URL with credentials.
jq -r '.[] | .url + " " + .branch' <<<"$apps" | while read -r url branch; do
  [[ "$url" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]+)?/[A-Za-z0-9._/-]+$ ]] || die "$file: app URL must be http(s)://host/owner/repository without credentials (got '$url')"
  [[ "$branch" =~ ^[A-Za-z0-9._/-]+$ ]] || die "$file: app version of $url must be a tag, branch or commit (got '$branch')"
done

product_image="${COMPASS_PRODUCT_IMAGE:-ghcr.io/libertalia-eu/compass-frappe:$(bash "$root/ci/frappe-image-tag.sh")}"
if [ "$apps" = "[]" ]; then
  [ -n "$ref_only" ] || echo "No own apps: the customer runs the product image unchanged, nothing to build." >&2
  echo "$product_image"
  exit 0
fi

release="${COMPASS_RELEASE:-$(git -C "$root" describe --tags --always)}"
[[ "$release" =~ ^[A-Za-z0-9._-]+$ ]] || die "release name '$release' does not fit into an image tag"
hash="$(printf '%s\n%s\n' "$apps" "$product_image" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-12)"
image="$registry/compass-frappe:$release-$customer-$hash"
[ -z "$ref_only" ] || { echo "$image"; exit 0; }

context="$(mktemp -d)"
trap 'rm -rf "$context"' EXIT
printf '%s\n' "$apps" >"$context/apps.json"
secret=()
[ -z "${COMPASS_GIT_TOKEN:-}" ] || secret=(--secret "id=git_token,env=COMPASS_GIT_TOKEN")
# The servers and the product image are linux/amd64; the build runs the same platform on an Apple Silicon Mac too.
docker buildx build "$context" --file "$root/frappe/customer.Containerfile" --platform linux/amd64 \
  --build-arg "PRODUCT_IMAGE=$product_image" ${secret[@]+"${secret[@]}"} --tag "$image" --push
echo "$image"
