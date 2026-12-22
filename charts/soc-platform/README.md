# Monitor the cluster running the SOC

Collection is off by default. Enable it on one release per cluster. The chart and
the Devices install command use the same names and checkpoint directories, so
choose one way to install the collectors. Keep the SOC in a separate namespace.

## Before enabling collection

1. Prepare the `soc-agent` namespace outside this release. Its Pod Security
   label must allow host paths (`pod-security.kubernetes.io/enforce: privileged`).
   Restrict who can deploy there. Make the registry pull Secrets named in
   `imagePullSecrets` available there too. Both collectors copy their Vector
   configuration from the SOC image.
2. In **Devices**, choose **Kubernetes cluster**, enter one name for the cluster,
   select **Token only** and choose **Add device**. This needs a recent sign-in
   and a SOC version that offers Token only for Kubernetes.
3. Save the token under the key `device_token` in a Secret in `soc-agent`. The
   SOC shows it only once. Keep the token out of values, shell arguments and Git.
   If you use Sealed Secrets, seal it for the exact name and namespace. Wait
   for the Secret to exist before enabling collection. Argo CD sync waves do
   not order separate applications.
4. When network policies are enabled, allow the log reader to reach the
   Kubernetes API as described below. Check that `networkPolicy.dnsTo` matches
   the cluster's DNS pods.

Check the taints on every node you want to monitor. Both collectors tolerate
the control-plane taint automatically. Add only the extra tolerations needed
for your nodes. Server placement settings do not apply to collectors. The
audit reader still runs only on control-plane nodes.

For example, to include workers tainted with `example.net/class` and effect
`NoSchedule`, set these release values. Omit `tolerations` on untainted workers.

```yaml
kubernetesAgent:
  enabled: true
  existingSecret: soc-agent-v1
  tolerations:
    - key: example.net/class
      operator: Exists
      effect: NoSchedule
```

The chart mounts the token read-only. Events and heartbeats go directly to the
release's aggregator on TCP 8080. Only use this on a protected network because
HTTP exposes the bearer token and logs to anyone who can read that traffic.
Collector startup is independent of the SOC API. A missing Secret or registry
credential can leave the collector rollout unhealthy.

## Kubernetes API access

The chart's network policies allow DNS and delivery to the aggregator. The pod
log reader also needs to watch metadata for pods, namespaces and nodes. Add a
policy for your cluster's API endpoint. Do not grant this to the audit reader.

For example, append this entry to `extraObjects` if the network plugin sees
the API server's endpoint address. Replace the example IP and port with the
destination the plugin actually sees after Service routing.

```yaml
extraObjects:
  - apiVersion: networking.k8s.io/v1
    kind: NetworkPolicy
    metadata:
      namespace: soc-agent
      name: soc-agent-api
    spec:
      podSelector:
        matchLabels:
          app.kubernetes.io/name: soc-platform
          app.kubernetes.io/instance: "{{ .Release.Name }}"
          app.kubernetes.io/component: agent
      policyTypes: [Egress]
      egress:
        - to:
            - ipBlock: {cidr: 192.0.2.10/32}
          ports: [{protocol: TCP, port: 6443}]
```

For Cilium clusters that identify the API server by entity, use a
`CiliumNetworkPolicy` instead of the IP rule. Keep the same namespace and
pod labels in `endpointSelector.matchLabels`. Allow egress to
[`kube-apiserver`](https://docs.cilium.io/en/stable/security/policy/layer3/#access-to-from-kube-apiserver)
on the API endpoint's TCP port. Append the policy to any existing
`extraObjects`. Verify access from the control plane and workers.

## Verify and recover

- Compare `kubectl get nodes` with `kubectl -n soc-agent get pods -o wide`.
  Expect one `soc-agent` pod on every intended node. A DaemonSet can report
  all desired pods ready while a taint excludes a node entirely.
- Check Devices for heartbeat problems and find a recent container log from
  **each** node in Search under the registered cluster name. A node that
  never sent a heartbeat cannot be reported as offline. The log reader
  reads `/var/log/pods` and needs containerd or CRI-O.
- Check `soc-agent-audit` on nodes labelled `node-role.kubernetes.io/control-plane`.
  It reads `/var/log/kubernetes/audit/audit*.log`. Enable audit logging at the API
  server separately. Without audit events, Devices reports `audit_silent` after
  the silence window while container collection continues.
- For a lost or compromised token, remove the device in Devices and register
  it again. Provision a new named Secret and change `existingSecret` to roll
  both collectors. Vector reads the token at startup. Allow for a gap during
  rotation and token sync, then verify ingestion before retiring the old Secret.
- Set `kubernetesAgent.enabled` to `false` to stop collection. The externally
  managed namespace, Secrets and node checkpoints remain. Remove the device
  separately to revoke the token. A Helm sync cannot re-register it. After a
  database restore, recheck any revocations made since the backup.
