#!/usr/bin/env bash
#
# Render checks for the soc-platform chart: the settings it must refuse to render without, which pod gets which key,
# and the network paths that keep the pods reading hostile events away from the internet.
#
# Dependencies: helm and yq. Run from anywhere: bash scripts/check-soc-platform-render.sh
set -euo pipefail

chart="$(cd "$(dirname "$0")/.." && pwd)/charts/soc-platform"
values="$chart/ci/ct-values.yaml"
rendered=$(mktemp)
trap 'rm -f "$rendered" "$rendered.model" "$rendered.agent"' EXIT

fail() { echo "::error file=charts/soc-platform::$1"; exit 1; }
# same <what> <want> <got>
same() { [ "$2" = "$3" ] || fail "$1: want '$2', got '$3'"; }
# expect_fail <message> <helm args...>: the render must fail, and for that reason.
expect_fail() {
  local want=$1 out
  shift
  if out=$(helm template soc "$chart" -f "$values" "$@" 2>&1); then fail "render with $* must fail with '$want'"; fi
  grep -qF "$want" <<<"$out" || fail "render with $* failed for the wrong reason: $out"
}

helm lint "$chart" -f "$values"
helm template soc "$chart" -f "$values" >"$rendered"

expect_fail 'image.repository and image.tag are required' --set image.tag=
expect_fail 'origin is required' --set origin=
expect_fail 'networkPolicy.ingressFrom is empty' --set networkPolicy.ingressFrom=null
expect_fail 'networkPolicy.ingressFrom and networkPolicy.intakeFrom are empty' --set networkPolicy.ingressFrom=null --set route.ui.enabled=false
expect_fail 'route.ui.parentRefs is empty' --set route.ui.parentRefs=null

# users <secret key>: the containers that read it.
users() {
  key=$1 yq e -N 'select(.spec.template) | .spec.template.spec | ((.initContainers // []) + .containers)[] | select((.env // [])[] | .valueFrom.secretKeyRef.key == strenv(key)) | .name' "$rendered" | sort -u | xargs
}
same 'containers with the master key' 'api' "$(users SOC_MASTER_KEY)"
same 'containers with the store key' 'puller' "$(users SOC_STORE_KEY)"
same 'containers with the Postgres owner password' 'dump migrate postgres' "$(users postgres-owner)"
same 'containers with the ClickHouse owner password' 'clickhouse migrate' "$(users clickhouse-owner)"
same 'containers with the push intake token' 'api vector' "$(users push-intake)"
same 'containers with the token sync token' 'puller vector' "$(users token-sync)"
for role in api detector investigator egress puller; do
  same "containers with the Postgres password of $role" "$(printf '%s\n' migrate "$role" | sort | xargs)" "$(users "$role-db")"
done

# Every value a container reads is one make-secrets.sh makes, from the Secret it puts it in.
made=$(sed -n 's/^for name in \(.*\); do$/\1/p' "$chart/make-secrets.sh" | xargs -n1 printf 'soc-passwords/%s\n')
made=$(printf '%s\n' "$made" soc-master-key/SOC_MASTER_KEY soc-passwords/SOC_STORE_KEY | sort | xargs)
read_keys=$(yq e -N 'select(.spec.template) | .spec.template.spec | ((.initContainers // []) + .containers)[] | (.env // [])[] | select(.valueFrom.secretKeyRef) | .valueFrom.secretKeyRef | .name + "/" + .key' "$rendered" | sort -u | xargs)
same 'secret values read and made' "$made" "$read_keys"

# A long release name is cut in the script as it is in the chart. Stubs, because the script runs the SOC image.
stubs=$(mktemp -d)
trap 'rm -rf "$rendered" "$rendered.model" "$rendered.agent" "$stubs"' EXIT
printf '#!/bin/sh\necho SOC_STORE_KEY=x\n' >"$stubs/docker"
printf '#!/bin/sh\necho x\n' >"$stubs/openssl"
chmod +x "$stubs/docker" "$stubs/openssl"
# The 41st character is a hyphen, which the chart drops too.
long=soc-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-bbbbbbbbb
made=$(PATH="$stubs:$PATH" sh "$chart/make-secrets.sh" "$long" 211 image)
same 'namespace type of the Secrets' '!!str !!str' "$(yq e -N '.metadata.namespace | tag' - <<<"$made" | xargs)"
secrets=$(yq e -N '.metadata.name' - <<<"$made" | sort | xargs)
same 'Secret names of a long release name' "$secrets" "$(helm template "$long" "$chart" -f "$values" | yq e -N 'select(.spec.template) | .spec.template.spec | ((.initContainers // []) + .containers)[] | (.env // [])[] | .valueFrom.secretKeyRef.name | select(. != null)' - | sort -u | xargs)"
# A longer StatefulSet name gets no pods, because the revision label made from it passes 63 characters.
same 'StatefulSet names over 52 characters' '' "$(helm template "$long" "$chart" -f "$values" | yq e -N 'select(.kind == "StatefulSet") | .metadata.name | select(length > 52)' - | xargs)"
# Kubernetes refuses a label that is not a string.
same 'type of the instance label of a release named true' '!!str' "$(helm template true "$chart" -f "$values" | yq e -N '.metadata.labels."app.kubernetes.io/instance" | tag' - | sort -u | xargs)"

# Only these three may leave the cluster. The detector and the investigator read hostile events.
outbound=$(yq e -N 'select(.kind == "NetworkPolicy") | select([.spec.egress[].to[] | has("ipBlock")] | any) | .metadata.labels."app.kubernetes.io/component"' "$rendered" | sort | xargs)
same 'pods with a way out' 'api egress puller' "$outbound"
# A lookup of <data>.example.net carries data out, so DNS counts as a way out too.
dns=$(yq e -N 'select(.kind == "NetworkPolicy") | select([.spec.egress[].ports[]? | .port == 53] | any) | .metadata.labels."app.kubernetes.io/component"' "$rendered" | sort | xargs)
same 'pods that reach DNS' 'aggregator api egress puller' "$dns"
to_egress=$(yq e -N 'select(.kind == "NetworkPolicy" and .metadata.labels."app.kubernetes.io/component" == "egress") | .spec.ingress[].from[].podSelector.matchLabels."app.kubernetes.io/component"' "$rendered" | xargs)
same 'pods that reach egress' 'investigator' "$to_egress"
# A model in the cluster is reached only by egress, never by the pods that read hostile events.
model=$(helm template soc "$chart" -f "$values" --set 'networkPolicy.egressTo[0].to[0].podSelector.matchLabels.app=model' --set 'networkPolicy.egressTo[0].ports[0].port=9999' | yq e -N 'select(.kind == "NetworkPolicy") | select([.spec.egress[] | select(.to[0].podSelector.matchLabels.app == "model") | .ports[].port == 9999] | any) | .metadata.labels."app.kubernetes.io/component"' - | xargs)
same 'pods that reach an in-cluster model' 'egress' "$model"
# The chart's own model: only egress reaches it and it has no way out. Its download has one, and nothing reaches that.
file='{name: tiny-Q8_0, url: "https://models.example.net/tiny.gguf", sha256: aaaa}'
with_model() { helm template soc "$chart" -f "$values" -f <(echo "model: {enabled: true, files: [$file]}") "$@"; }
with_model >"$rendered.model"
expect_fail 'model.files is empty' --set model.enabled=true
# policy <component> <ingress|egress>: how many rules its policy has.
policy() { component=$1 side=$2 yq e -N 'select(.kind == "NetworkPolicy" and .metadata.labels."app.kubernetes.io/component" == strenv(component)) | .spec[strenv(side)] | length' "$rendered.model"; }
same 'ways out of the model' '0' "$(policy model egress)"
same 'ways into the model download' '0' "$(policy model-download ingress)"
same 'ways out of the model download' '2' "$(policy model-download egress)"
to_model=$(yq e -N 'select(.kind == "NetworkPolicy" and .metadata.labels."app.kubernetes.io/component" == "model") | .spec.ingress[] | .from[].podSelector.matchLabels."app.kubernetes.io/component" + ":" + .ports[].port' "$rendered.model" | xargs)
same 'pods that reach the model' 'egress:8080' "$to_model"
from_egress=$(yq e -N 'select(.kind == "NetworkPolicy" and .metadata.labels."app.kubernetes.io/component" == "egress") | .spec.egress[].to[].podSelector.matchLabels | select(."app.kubernetes.io/component" == "model") | ."app.kubernetes.io/component"' "$rendered.model")
same 'egress may reach the model' 'model' "$from_egress"
# A Job cannot be changed, so another file must give another Job.
job() { yq e -N 'select(.kind == "Job") | .metadata.name' -; }
[ "$(job <"$rendered.model")" != "$(file=${file/aaaa/bbbb}; with_model | job)" ] || fail 'a changed model file must rename the download Job'
# Every pod has a policy, with the model and without it.
for render in "$rendered" "$rendered.model"; do
  pods=$(yq e -N 'select(.spec.template) | .spec.template.metadata.labels."app.kubernetes.io/component"' "$render" | sort | xargs)
  policies=$(yq e -N 'select(.kind == "NetworkPolicy") | .spec.podSelector.matchLabels."app.kubernetes.io/component"' "$render" | sort | xargs)
  same 'pods with a network policy' "$pods" "$policies"
done
# The gateway may reach the public intake port and never the private ones beside it.
intake=$(yq e -N 'select(.kind == "NetworkPolicy" and .metadata.labels."app.kubernetes.io/component" == "aggregator") | .spec.ingress[] | select(.from[0].podSelector.matchLabels | has("gateway.networking.k8s.io/gateway-name")) | .ports[].port' "$rendered" | xargs)
same 'aggregator ports open to the gateway' '8080' "$intake"
# A public gateway may be let in to the intake without reaching the operator's page.
intake_only=$(helm template soc "$chart" -f "$values" --set 'networkPolicy.intakeFrom[0].podSelector.matchLabels.app=public' | yq e -N 'select(.kind == "NetworkPolicy") | select([.spec.ingress[].from[] | .podSelector.matchLabels.app == "public"] | any) | .metadata.labels."app.kubernetes.io/component"' - | xargs)
same 'pods an intake-only peer reaches' 'aggregator' "$intake_only"
private=$(yq e -N 'select(.kind == "NetworkPolicy" and .metadata.labels."app.kubernetes.io/component" == "aggregator") | .spec.ingress[] | select(.from[0].podSelector.matchLabels | has("app.kubernetes.io/component")) | .from[0].podSelector.matchLabels."app.kubernetes.io/component" + ":" + (.ports[0].port | tostring)' "$rendered" | sort | xargs)
same 'private aggregator ports' 'api:8083 puller:8081 puller:8082' "$private"

# Placement and the registry login reach every pod.
placed=$(helm template soc "$chart" -f "$values" --set nodeSelector.disk=big --set 'tolerations[0].key=big' --set 'imagePullSecrets[0].name=big' | yq e -N 'select(.spec.template) | .spec.template.spec | (.nodeSelector.disk, .tolerations[0].key, .imagePullSecrets[0].name)' - | sort -u | xargs)
same 'placement and registry login on every pod' 'big' "$placed"

# The server may be pinned to one node. Collectors must still cover every eligible node.
same 'collectors disabled by default' '' "$(yq e -N 'select(.kind == "DaemonSet") | .metadata.name' "$rendered")"
helm template lab "$chart" -f "$values" --namespace security --set nodeSelector.disk=big \
  --set 'tolerations[0].key=server' --set-json 'kubernetesAgent.tolerations=[{"key":"example.net/class","operator":"Exists","effect":"NoSchedule"}]' \
  --set kubernetesAgent.enabled=true --set kubernetesAgent.existingSecret=collector-v2 >"$rendered.agent"
collectors() { yq e -N "select(.kind == \"DaemonSet\") | .spec.template | $1" "$rendered.agent" | sort | xargs; }
same 'collectors' 'agent agent-audit' "$(collectors '.metadata.labels."app.kubernetes.io/component"')"
same 'collectors ignore server placement' '' "$(collectors '.spec.nodeSelector.disk | select(. != null)')"
tolerations='example.net/class/Exists/NoSchedule,node-role.kubernetes.io/control-plane/Exists/NoSchedule'
same 'each collector tolerates control-plane and configured taints only' "$tolerations $tolerations" \
  "$(collectors '.spec.tolerations | map(.key + "/" + .operator + "/" + .effect) | sort | join(",")')"
same 'only the log reader needs API access' 'false true' "$(collectors '.spec.automountServiceAccountToken')"
same 'service account by collector' 'agent-audit/false agent/true' \
  "$(collectors '.metadata.labels."app.kubernetes.io/component" + "/" + (.spec.automountServiceAccountToken | tostring)')"
same 'read-only Vector credentials' 'soc soc' \
  "$(collectors '.spec.containers[] | select(.name == "vector") | .volumeMounts[] | select(.mountPath == "/etc/vector/soc" and .readOnly == true) | .name')"
same 'intake annotation projected to file' 'intake_url intake_url' \
  "$(collectors ".spec.volumes[] | select(.name == \"soc\") | .projected.sources[].downwardAPI.items[]? | select(.fieldRef.fieldPath == \"metadata.annotations['soc-agent/intake']\") | .path")"
same 'mounted device credentials' 'collector-v2/device_token collector-v2/device_token' \
  "$(collectors '.spec.volumes[].projected.sources[]? | select(.secret) | .secret.name + "/" + .secret.items[].key')"
same 'internal intake' 'http://lab-aggregator.security.svc:8080/ http://lab-aggregator.security.svc:8080/' \
  "$(collectors '.metadata.annotations[] | select(test("^http://"))')"
# Hubble's export folder alone, read only: the runtime folder above it holds Cilium's API socket.
same 'collectors that read Hubble flows' 'agent:/var/run/cilium/hubble:true' \
  "$(collectors '.metadata.labels."app.kubernetes.io/component" as $name | .spec.containers[] | select(.name == "vector") | .volumeMounts[] | select(.name == "hubble") | $name + ":" + .mountPath + ":" + (.readOnly | tostring)')"
# A node without Cilium has no such folder, and its pod must still start.
same 'Cilium folders of the host' '/var/run/cilium/hubble:DirectoryOrCreate' \
  "$(collectors '.spec.volumes[] | select(.hostPath.path | test("cilium")) | .hostPath.path + ":" + .hostPath.type')"
access=$(yq e -N 'select(.kind == "NetworkPolicy") | .metadata.labels."app.kubernetes.io/component" as $target |
  .spec.ingress[]? | .ports[].port as $port | .from[]? | select(.namespaceSelector.matchLabels."kubernetes.io/metadata.name" == "soc-agent") |
  .podSelector.matchLabels."app.kubernetes.io/component" + "/" + $target + ":" + ($port | tostring)' "$rendered.agent" | sort | xargs)
same 'collector ingress' 'agent-audit/aggregator:8080 agent/aggregator:8080' "$access"
namespaces=$(helm template lab "$chart" -f "$values" --namespace 211 --set kubernetesAgent.enabled=true --set kubernetesAgent.existingSecret=collector-v2 |
  yq e -N 'select(.kind == "NetworkPolicy" and .metadata.namespace == "soc-agent") | .spec.egress[].to[] |
    select(.podSelector.matchLabels."app.kubernetes.io/component" == "aggregator") | .namespaceSelector.matchLabels."kubernetes.io/metadata.name" | tag' - | xargs)
same 'collector destination namespaces are strings' '!!str !!str' "$namespaces"
expect_fail 'kubernetesAgent.existingSecret is required' --set kubernetesAgent.enabled=true

echo 'PASS: soc-platform render checks'
