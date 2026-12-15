#!/usr/bin/env bash

# Copyright 2026 The Knative Authors
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Installs Knative Serving (with Kourier) and Eventing on the current cluster,
# deploys eventing-github from source with ko, and checks that a GitHubSource
# becomes Ready. The GitHub webhook API is replaced by an in-cluster fake
# (test/test_images/fake-github) through spec.githubAPIURL, so no credentials
# are needed.
#
# Requires: kubectl and ko on PATH, a current kube context (e.g. KinD) and
# KO_DOCKER_REPO set (kind.local for KinD).

set -euo pipefail

SERVING_VERSION="${SERVING_VERSION:-knative-v1.24.2}"
KOURIER_VERSION="${KOURIER_VERSION:-knative-v1.24.2}"
EVENTING_VERSION="${EVENTING_VERSION:-knative-v1.24.1}"
TEST_NAMESPACE="${TEST_NAMESPACE:-githubsource-e2e}"
# When true, also report what happens with the real api.github.com and a dummy
# token (expected: webhook creation fails, so the source never becomes Ready).
CHECK_REAL_API="${CHECK_REAL_API:-false}"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

header() { echo; echo "=== $*"; }

dump_state() {
  header "Diagnostics"
  kubectl get githubsources -A -o wide || true
  kubectl get githubsources -A -o yaml || true
  kubectl get ksvc,kingress -A || true
  kubectl get pods -A || true
  kubectl -n knative-sources logs deploy/github-controller-manager --tail=200 || true
  kubectl -n "${TEST_NAMESPACE}" logs deploy/fake-github --tail=50 || true
  kubectl get events -A --sort-by=.lastTimestamp | tail -50 || true
}
trap 'rc=$?; [ $rc -ne 0 ] && dump_state; exit $rc' EXIT

header "Installing Knative Serving ${SERVING_VERSION} and Kourier ${KOURIER_VERSION}"
kubectl apply -f "https://github.com/knative/serving/releases/download/${SERVING_VERSION}/serving-crds.yaml"
kubectl wait --for=condition=Established --all crd --timeout=120s
kubectl apply -f "https://github.com/knative/serving/releases/download/${SERVING_VERSION}/serving-core.yaml"
kubectl apply -f "https://github.com/knative-extensions/net-kourier/releases/download/${KOURIER_VERSION}/kourier.yaml"
kubectl patch configmap/config-network -n knative-serving --type merge \
  -p '{"data":{"ingress-class":"kourier.ingress.networking.knative.dev"}}'

header "Installing Knative Eventing ${EVENTING_VERSION}"
kubectl apply -f "https://github.com/knative/eventing/releases/download/${EVENTING_VERSION}/eventing-crds.yaml"
kubectl wait --for=condition=Established --all crd --timeout=120s
kubectl apply -f "https://github.com/knative/eventing/releases/download/${EVENTING_VERSION}/eventing-core.yaml"

for ns in knative-serving kourier-system knative-eventing; do
  kubectl wait deployment --all -n "${ns}" --for=condition=Available --timeout=300s
done

header "Deploying eventing-github from source"
ko apply -f config/
kubectl wait deployment --all -n knative-sources --for=condition=Available --timeout=300s

header "Deploying the fake GitHub API and the GitHubSource"
kubectl create namespace "${TEST_NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -
ko resolve -f test/config/fake-github.yaml | kubectl apply -n "${TEST_NAMESPACE}" -f -
kubectl rollout status deployment/fake-github -n "${TEST_NAMESPACE}" --timeout=180s
sed "s/__NAMESPACE__/${TEST_NAMESPACE}/g" test/config/githubsource-ready.yaml \
  | kubectl apply -n "${TEST_NAMESPACE}" -f -

header "Waiting for the GitHubSource to become Ready"
kubectl wait ksvc/event-display -n "${TEST_NAMESPACE}" --for=condition=Ready --timeout=300s
kubectl wait githubsource/githubsource-ready -n "${TEST_NAMESPACE}" --for=condition=Ready --timeout=300s

hook_id="$(kubectl get githubsource/githubsource-ready -n "${TEST_NAMESPACE}" -o jsonpath='{.status.webhookIDKey}')"
if [ -z "${hook_id}" ]; then
  echo "FAIL: GitHubSource is Ready but status.webhookIDKey is empty"
  exit 1
fi
if ! kubectl logs deploy/fake-github -n "${TEST_NAMESPACE}" | grep -q "created hook ${hook_id}"; then
  echo "FAIL: the fake GitHub API never received the webhook creation call"
  exit 1
fi

kubectl get githubsource/githubsource-ready -n "${TEST_NAMESPACE}" \
  -o jsonpath='{range .status.conditions[*]}{.type}={.status}{"\n"}{end}'
echo "PASS: GitHubSource became Ready (webhook id ${hook_id})"

if [ "${CHECK_REAL_API}" = "true" ]; then
  header "For comparison: the same source against api.github.com with a dummy token"
  sed -e "s/__NAMESPACE__/${TEST_NAMESPACE}/g" -e "s/name: githubsource-ready/name: githubsource-real-api/" \
      -e "/githubAPIURL:/d" test/config/githubsource-ready.yaml \
    | awk 'BEGIN{RS="---\n"; ORS="---\n"} /kind: GitHubSource/' \
    | kubectl apply -n "${TEST_NAMESPACE}" -f -
  sleep 60
  kubectl get githubsource/githubsource-real-api -n "${TEST_NAMESPACE}" \
    -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}' || true
fi
