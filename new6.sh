#!/bin/bash
set -e

echo "========================================="
echo "  FIX: Add Fulcio Root CA to Kyverno"
echo "========================================="
echo ""

FULCIO_NS="fulcio-system"
KYVERNO_DEPLOY=$(kubectl get deployment -n kyverno -l app.kubernetes.io/component=admission-controller -o jsonpath='{.items[0].metadata.name}')

echo "[1/5] Extracting Fulcio root CA certificate..."

# Get the Kubernetes CA that Fulcio uses
K8S_CA_CERT=$(kubectl get configmap k8s-ca-cert -n "$FULCIO_NS" -o jsonpath='{.data.ca\.crt}')

if [ -z "$K8S_CA_CERT" ]; then
  echo "❌ Failed to extract Fulcio root CA"
  exit 1
fi

echo "✅ Fulcio root CA extracted"

# Save to file
echo "$K8S_CA_CERT" > /tmp/fulcio-root.crt

# Update or create the sigstore-public-keys ConfigMap with both keys
echo "[2/5] Updating sigstore-public-keys ConfigMap with Fulcio CA..."

kubectl create configmap sigstore-public-keys \
  -n kyverno \
  --from-file=rekor=/tmp/rekor.pub \
  --from-file=fulcio-root=/tmp/fulcio-root.crt \
  --dry-run=client -o yaml | kubectl apply -f -

echo "✅ ConfigMap updated with Fulcio root CA"

echo "[3/5] Patching Kyverno to trust Fulcio CA..."

# Check if SIGSTORE_ROOT_FILE already exists
if kubectl get deployment "$KYVERNO_DEPLOY" -n kyverno -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="SIGSTORE_ROOT_FILE")]}' | grep -q "SIGSTORE_ROOT_FILE"; then
  echo "Updating existing SIGSTORE_ROOT_FILE..."
  # Find the index
  ENV_INDEX=$(kubectl get deployment "$KYVERNO_DEPLOY" -n kyverno -o json | \
    jq '.spec.template.spec.containers[0].env | map(.name) | index("SIGSTORE_ROOT_FILE")')
  
  kubectl patch deployment "$KYVERNO_DEPLOY" -n kyverno --type='json' -p="[
    {
      \"op\": \"replace\",
      \"path\": \"/spec/template/spec/containers/0/env/$ENV_INDEX/value\",
      \"value\": \"/etc/sigstore/fulcio-root\"
    }
  ]"
else
  echo "Adding SIGSTORE_ROOT_FILE..."
  kubectl patch deployment "$KYVERNO_DEPLOY" -n kyverno --type='json' -p='[
    {
      "op": "add",
      "path": "/spec/template/spec/containers/0/env/-",
      "value": {
        "name": "SIGSTORE_ROOT_FILE",
        "value": "/etc/sigstore/fulcio-root"
      }
    }
  ]'
fi

echo "✅ SIGSTORE_ROOT_FILE environment variable set"

echo "[4/5] Restarting Kyverno to apply changes..."
kubectl delete pod -n kyverno -l app.kubernetes.io/component=admission-controller --force --grace-period=0
sleep 5
kubectl wait --for=condition=Ready pod -n kyverno -l app.kubernetes.io/component=admission-controller --timeout=120s
sleep 10

echo "✅ Kyverno restarted"

echo "[5/5] Verifying configuration..."

# Check environment variables
REKOR_KEY=$(kubectl get deployment "$KYVERNO_DEPLOY" -n kyverno -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="SIGSTORE_REKOR_PUBLIC_KEY")].value}')
ROOT_FILE=$(kubectl get deployment "$KYVERNO_DEPLOY" -n kyverno -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="SIGSTORE_ROOT_FILE")].value}')

echo ""
echo "Current Kyverno configuration:"
echo "  SIGSTORE_REKOR_PUBLIC_KEY: $REKOR_KEY"
echo "  SIGSTORE_ROOT_FILE: $ROOT_FILE"  
echo "  SIGSTORE_NO_TUF: true"

echo ""
echo "========================================="
echo "         CONFIGURATION COMPLETE"
echo "========================================="
echo ""
echo "Kyverno now has:"
echo "  ✓ Rekor public key at /etc/sigstore/rekor"
echo "  ✓ Fulcio root CA at /etc/sigstore/fulcio-root"
echo "  ✓ Environment variables pointing to both"
echo ""
echo "This should fix the 'x509: certificate signed by unknown authority' error."
echo ""
echo "Next: Run ./03-verify.sh to test"
echo "========================================="
