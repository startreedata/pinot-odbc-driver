#!/usr/bin/env bash
# Copyright 2026 StarTree Inc.
#
# Licensed under the StarTree Community License (the "License"); you may not
# use this file except in compliance with the License. You may obtain a copy
# of the License at http://www.startree.ai/startree-community-license
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS, WITHOUT
# WARRANTIES OF ANY KIND, either express or implied. See the License for the
# specific language governing permissions and limitations under the License.

# Brings up the Apache Pinot batch quickstart in Docker (same pattern as the
# other Pinot client integration tests), waits until the baseballStats table
# is queryable, then runs the ODBC live integration tests against it.
#
# Usage:
#   test/run_docker_integration.sh [path-to-live_integration_tests]
#
# Environment overrides:
#   PINOT_IMAGE      docker image       (default apachepinot/pinot:1.5.1)
#   CONTAINER_NAME   container name     (default pinot-odbc-quickstart)
#   BROKER_PORT      host broker port   (default 8000, 0 for automatic)
#   CONTROLLER_PORT  host controller port (default 9000, 0 for automatic)
#   READY_TIMEOUT    seconds to wait for the table (default 600)
#   KEEP_CLUSTER=1   leave the container running after the tests

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEST_BIN="${1:-${SCRIPT_DIR}/../build/live_integration_tests}"

PINOT_IMAGE="${PINOT_IMAGE:-apachepinot/pinot:1.5.1}"
CONTAINER_NAME="${CONTAINER_NAME:-pinot-odbc-quickstart}"
BROKER_PORT="${BROKER_PORT:-8000}"
CONTROLLER_PORT="${CONTROLLER_PORT:-9000}"
READY_TIMEOUT="${READY_TIMEOUT:-600}"

if [[ ! -x "$TEST_BIN" ]]; then
  echo "live_integration_tests binary not found at $TEST_BIN" >&2
  echo "Build it first: cmake --build build" >&2
  exit 1
fi

cleanup() {
  if [[ "${KEEP_CLUSTER:-0}" != "1" ]]; then
    echo "Tearing down container ${CONTAINER_NAME}..."
    docker rm -f "${container_id}" >/dev/null 2>&1 || true
  else
    echo "KEEP_CLUSTER=1 set; leaving ${CONTAINER_NAME} running."
  fi
}

# A name collision must leave the existing container alone. Only install
# cleanup after we own a container, including when port binding fails at start.
echo "Starting Pinot quickstart (${PINOT_IMAGE}) as ${CONTAINER_NAME}..."
container_id=$(docker create --name "${CONTAINER_NAME}" \
  -p "${CONTROLLER_PORT}:9000" \
  -p "${BROKER_PORT}:8000" \
  "${PINOT_IMAGE}" QuickStart -type batch)
trap cleanup EXIT
docker start "${container_id}" >/dev/null

# Docker can publish both IPv4 and IPv6 bindings. Read one host port per service.
BROKER_PORT=$(docker port "${container_id}" 8000/tcp | sed -n '1s/.*://p')
CONTROLLER_PORT=$(docker port "${container_id}" 9000/tcp | sed -n '1s/.*://p')

echo -n "Waiting for baseballStats to become queryable"
deadline=$(( $(date +%s) + READY_TIMEOUT ))
# The quickstart creates the table before its segments finish loading, during
# which count(*) answers a well-formed, error-free {"rows":[[0]]}. Gating only
# on response shape would let the tests run against an empty table, so require a
# positive count (first digit non-zero) to confirm the data is actually loaded.
until response=$(curl -s -m 5 -X POST -H 'Content-Type: application/json' \
        -d '{"sql":"SELECT count(*) FROM baseballStats"}' \
        "http://localhost:${BROKER_PORT}/query/sql" 2>/dev/null) \
      && echo "$response" | grep -qE '"rows":\[\[[1-9]' \
      && ! echo "$response" | grep -q '"errorCode"'; do
  if (( $(date +%s) > deadline )); then
    echo
    echo "Pinot quickstart did not become ready within ${READY_TIMEOUT}s" >&2
    docker logs --tail 50 "${container_id}" >&2 || true
    exit 1
  fi
  if ! docker inspect -f '{{.State.Running}}' "${container_id}" 2>/dev/null | grep -q true; then
    echo
    echo "Pinot container exited unexpectedly" >&2
    docker logs --tail 50 "${container_id}" >&2 || true
    exit 1
  fi
  echo -n "."
  sleep 5
done
echo " ready."

export PINOT_BROKER="localhost:${BROKER_PORT}"
export PINOT_CONTROLLER="localhost:${CONTROLLER_PORT}"
echo "Running ${TEST_BIN} against broker=${PINOT_BROKER} controller=${PINOT_CONTROLLER}"
"${TEST_BIN}"
