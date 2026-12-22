#!/bin/sh
# Prints the two Secrets the chart needs, with new random values. Run it once, before the first install. The databases
# keep the first passwords, and without the first master key every secret saved in the SOC is lost.
#
#   sh make-secrets.sh <release> <namespace> <image> | kubectl create -f -
#
# Needs openssl, and Docker to run the SOC image, which derives the puller's key from the master key.
set -eu
[ $# = 3 ] || { echo 'usage: sh make-secrets.sh <release> <namespace> <image>' >&2; exit 2; }

# The chart cuts long release names the same way, in soc-platform.fullname.
prefix=$(printf %.45s "$1")
prefix=${prefix%-}

master=$(openssl rand -base64 32)
store=$(printf 'SOC_MASTER_KEY=%s\n' "$master" | docker run --rm -i "$3" store-key)
case $store in
  SOC_STORE_KEY=?*) ;;
  *) echo 'The image did not return the store key.' >&2; exit 1 ;;
esac

passwords=''
for name in postgres-owner clickhouse-owner api-db detector-db investigator-db egress-db puller-db api-ch detector-ch investigator-ch puller-ch aggregator-ch token-sync push-intake; do
  # The image accepts database passwords only as 64 lowercase hex characters.
  value=$(openssl rand -hex 32)
  passwords="$passwords
  $name: \"$value\""
done

# The master key has a Secret of its own, because a node can read every Secret its pods use, and only the api uses this one.
cat <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: $prefix-master-key
  namespace: "$2"
stringData:
  SOC_MASTER_KEY: "$master"
---
apiVersion: v1
kind: Secret
metadata:
  name: $prefix-passwords
  namespace: "$2"
stringData:
  SOC_STORE_KEY: "${store#SOC_STORE_KEY=}"$passwords
EOF
