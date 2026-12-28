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

## Hubble network flows

On a cluster that runs Cilium, the `soc-agent` pod on each node also reads
`/var/run/cilium/hubble/events*.log`, through a read-only mount of that folder
alone. Nothing is written there until you turn on Hubble's file export in your
own Cilium release. The setup page of the SOC's Kubernetes integration has the
values, with filters that keep the volume down. This needs a SOC image that
ships the `hubble_flow` stream, because the collectors take their Vector
configuration from it. A node without Cilium gets an empty folder.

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
- With Hubble's export on, search for the source `hubble_flow`.
- For a lost or compromised token, remove the device in Devices and register
  it again. Provision a new named Secret and change `existingSecret` to roll
  both collectors. Vector reads the token at startup. Allow for a gap during
  rotation and token sync, then verify ingestion before retiring the old Secret.
- Set `kubernetesAgent.enabled` to `false` to stop collection. With Argo CD, sync
  with pruning, because without it the collectors stay and keep sending. Check
  that `kubectl -n soc-agent get daemonsets` lists neither. The externally
  managed namespace, Secrets and node checkpoints remain. Remove the device
  separately to revoke the token. A Helm sync cannot re-register it. After a
  database restore, recheck any revocations made since the backup.

# Restore PostgreSQL from a dump

The api does not start when the database is empty but the dumps volume holds dumps, because the database was lost. These steps load a dump into the empty database. They replace the database `soc`, so do not run them against one you want to keep. ClickHouse is not touched. You need the master key the dump was made with, because the secrets in the dump open with no other key.

1. Set the namespace and the release name, and stop everything but the databases, so nothing dumps, migrates or accepts events during the restore. If Argo CD manages the release, turn off automated sync first.

   ```sh
   ns=soc-platform release=soc-platform
   # The chart cuts long release names the same way.
   release=$(printf %.41s "$release"); release=${release%-}
   for role in api detector investigator egress puller aggregator; do kubectl -n "$ns" scale deployment "$release-$role" --replicas=0; done
   ```

2. Start a pod that can read the dumps, with the same image as PostgreSQL, and list them.

   ```sh
   kubectl -n "$ns" apply -f - <<EOF
   apiVersion: v1
   kind: Pod
   metadata: {name: soc-dumps}
   spec:
     restartPolicy: Never
     automountServiceAccountToken: false
     securityContext: {runAsNonRoot: true, runAsUser: 1000, runAsGroup: 1000, fsGroup: 1000, seccompProfile: {type: RuntimeDefault}}
     containers:
       - name: dumps
         image: $(kubectl -n "$ns" get statefulset "$release-postgres" -o jsonpath='{.spec.template.spec.containers[0].image}')
         command: [sleep, infinity]
         securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
         volumeMounts: [{name: dumps, mountPath: /dumps, readOnly: true}]
     volumes: [{name: dumps, persistentVolumeClaim: {claimName: $release-dumps}}]
   EOF
   kubectl -n "$ns" wait --for=condition=Ready pod/soc-dumps
   kubectl -n "$ns" exec soc-dumps -- ls -l /dumps
   ```

3. Create the group roles. A dump holds grants to them but not the roles themselves, and the migrations that create them do not run again on a restored database.

   ```sh
   for role in soc_app soc_puller_app soc_detector_app soc_investigator_app soc_egress_app; do echo "select 'create role $role nologin' where not exists (select from pg_roles where rolname = '$role') \gexec"; done | kubectl -n "$ns" exec -i "$release-postgres-0" -- psql -U soc_owner -d postgres -v ON_ERROR_STOP=1
   ```

4. Replace the empty database with the dump you chose, and end the sign-in sessions it holds.

   ```sh
   dump=soc-<version>.dump
   kubectl -n "$ns" exec "$release-postgres-0" -- psql -U soc_owner -d postgres -v ON_ERROR_STOP=1 -c 'drop database if exists soc with (force)'
   kubectl -n "$ns" exec soc-dumps -- cat "/dumps/$dump" | kubectl -n "$ns" exec -i "$release-postgres-0" -- pg_restore -U soc_owner -d postgres --create --exit-on-error
   kubectl -n "$ns" exec "$release-postgres-0" -- psql -U soc_owner -d soc -v ON_ERROR_STOP=1 -c 'delete from public.sessions'
   ```

5. Remove the pod and start the api alone. Its migration creates the logins again with the passwords in your Secret.

   ```sh
   kubectl -n "$ns" delete pod soc-dumps
   kubectl -n "$ns" scale deployment "$release-api" --replicas=1
   ```

6. Sign in and revoke again every device token and secret you revoked after the dump was made, because the dump brings them back. Then start the rest, and turn automated sync back on.

   ```sh
   for role in detector investigator egress puller aggregator; do kubectl -n "$ns" scale deployment "$release-$role" --replicas=1; done
   ```
