#!/usr/bin/env bash
# Runs the tests in Docker against moto, a mock AWS.
set -euo pipefail
cd "$(dirname "$0")/.."

moto_image="motoserver/moto:5.1.22@sha256:1e3802c95726373544967b428201c548f0247c15b00db2d96a5ba0a77d8643b8"
name="aws-customer-access-test-$$"
trap 'docker rm -f "$name" >/dev/null 2>&1 || true; docker rmi "$name" >/dev/null 2>&1 || true' EXIT

# Files are copied in rather than mounted so this also works when Docker runs on another host.
docker build -q -t "$name" -f tests/Dockerfile . >/dev/null
docker run -d --name "$name" -e MOTO_IAM_LOAD_MANAGED_POLICIES=true "$moto_image" >/dev/null
docker run --rm --init --network "container:$name" "$name" tests/test.sh \
  || { echo "--- moto logs"; docker logs --tail 20 "$name"; exit 1; }
