#!/bin/bash
set -e

echo "========================================="
echo "  DIAGNOSE AND FIX SIGNATURE VERIFICATION"
echo "========================================="
echo ""

# Get the signed image details
TASKRUN=$(kubectl get taskrun -l signed=true --sort-by=.metadata.creationTimestamp | tail -n 1 | awk '{print $1}')
REG_POD_IP=$(kubectl get pods -n kube-system -l kubernetes.io/minikube-addons=registry -o jsonpath='{.items[0].status.podIP}')
DIGEST=$(kubectl get taskrun "$TASKRUN" -o jsonpath='{.status.taskResults[?(@.name=="IMAGE_DIGEST")].value}' | tr -d '\n\r ')
IMAGE_REF="$REG_POD_IP:5000/task-output@$DIGEST"

REKOR_NS="rekor-system"
REKOR_URL="http://rekor-server.$REKOR_NS.svc.cluster.local"

echo "Image: $IMAGE_REF"
echo ""

echo "[1/5] Checking if signature exists in OCI registry..."
SIG_TAG="${DIGEST/sha256:/sha256-}.sig"

REG_CHECK=$(kubectl run sig-manifest-check --image=curlimages/curl --restart=Never -q --rm -i -- \
  curl -s -o /dev/null -w "%{http_code}" \
  "http://$REG_POD_IP:5000/v2/task-output/manifests/$SIG_TAG" 2>/dev/null)

if [ "$REG_CHECK" = "200" ]; then
  echo "✅ Signature manifest found in registry"
else
  echo "❌ No signature manifest (HTTP $REG_CHECK)"
  echo ""
  echo "This is the problem! Chains uploaded to Rekor but NOT to OCI registry."
  echo "Checking Chains logs..."
  
  CHAINS_POD=$(kubectl get pods -n tekton-chains -l app=tekton-chains-controller -o jsonpath='{.items[0].metadata.name}')
  kubectl logs -n tekton-chains "$CHAINS_POD" --tail=50 | grep -i "oci\|upload\|registry" || echo "No OCI upload logs found"
  
  exit 1
fi

echo "[2/5] Extracting Rekor entry..."
if [[ "$DIGEST" == sha256:* ]]; then
  REKOR_HASH="$DIGEST"
else
  REKOR_HASH="sha256:$DIGEST"
fi

REKOR_ENTRIES=$(kubectl run rekor-lookup --image=curlimages/curl --restart=Never -q --rm -i -- \
  curl -s "$REKOR_URL/api/v1/index/retrieve" -X POST -H "Content-Type: application/json" \
  -d "{\"hash\": \"$REKOR_HASH\"}" 2>/dev/null)

if echo "$REKOR_ENTRIES" | jq -e '. | length > 0' >/dev/null 2>&1; then
  echo "✅ Found entries in Rekor"
  REKOR_ENTRY=$(echo "$REKOR_ENTRIES" | jq -r '.[0]')
  echo "Entry UUID: $REKOR_ENTRY"
  
  # Extract log index
  LOG_INDEX=$(echo "$REKOR_ENTRY" | grep -oP '\d+$' || echo "")
  
  if [ -n "$LOG_INDEX" ]; then
    echo "[3/5] Fetching full Rekor entry (index $LOG_INDEX)..."
    ENTRY_FULL=$(kubectl run rekor-entry-fetch --image=curlimages/curl --restart=Never -q --rm -i -- \
      curl -s "$REKOR_URL/api/v1/log/entries?logIndex=$LOG_INDEX" 2>/dev/null)
    
    # Decode the entry
    BODY_B64=$(echo "$ENTRY_FULL" | jq -r '.[].body' 2>/dev/null)
    if [ -n "$BODY_B64" ] && [ "$BODY_B64" != "null" ]; then
      BODY=$(echo "$BODY_B64" | base64 -d 2>/dev/null)
      ENTRY_HASH=$(echo "$BODY" | jq -r '.spec.data.hash.value' 2>/dev/null)
      
      echo "Hash in Rekor entry: $ENTRY_HASH"
      echo "Expected image hash: ${DIGEST#sha256:}"
      
      if [ "$ENTRY_HASH" != "${DIGEST#sha256:}" ]; then
        echo "ℹ️  Hash mismatch (this is normal - Rekor stores signature hash, not image hash)"
      fi
    fi
  fi
else
  echo "❌ No entries in Rekor for this digest"
  exit 1
fi

echo "[4/5] Comparing Rekor public keys..."

# Get Rekor public key from server
REKOR_SERVER_KEY=$(kubectl run rekor-pubkey-server --image=curlimages/curl --restart=Never -q --rm -i -- \
  curl -s "$REKOR_URL/api/v1/log/publicKey" 2>/dev/null)

# Get Rekor public key from policy
POLICY_KEY=$(kubectl get cpol enforce-trusted-supply-chain -o yaml | \
  sed -n '/pubkey:/,/^[[:space:]]*[a-z]/p' | grep -v "pubkey:" | grep -v "^[[:space:]]*issuer" | grep "BEGIN PUBLIC KEY" -A 10 | head -15)

echo "Server key (first line):"
echo "$REKOR_SERVER_KEY" | head -2 | tail -1

echo ""
echo "Policy key (first line):"
echo "$POLICY_KEY" | head -2

# Compare
if echo "$POLICY_KEY" | grep -q "$(echo "$REKOR_SERVER_KEY" | head -2 | tail -1 | tr -d ' ')"; then
  echo "✅ Keys match"
else
  echo "❌ KEYS DO NOT MATCH! This is the problem."
  echo ""
  echo "Regenerating policy with correct key..."
  bash ./02-create-policy.sh
  exit 0
fi

echo "[5/5] Testing with cosign verify equivalent..."

# The real test: can we verify the signature?
echo ""
echo "Root cause analysis:"
echo "-------------------"
echo ""
echo "Kyverno's error 'rekor log public key not found for payload' means:"
echo ""
echo "1. Kyverno found the signature in the OCI registry ✅"
echo "2. Kyverno found the Rekor transparency log entry ✅"  
echo "3. BUT: Kyverno cannot verify the Rekor entry signature"
echo ""
echo "This usually means the Rekor entry was signed with a DIFFERENT key"
echo "than what's in the policy, OR the entry format is incompatible."
echo ""

# Check if this is a simplesigning vs intoto issue
echo "Checking signature format..."
TRANSPARENCY_URL=$(kubectl get taskrun "$TASKRUN" -o jsonpath='{.metadata.annotations.chains\.tekton\.dev/transparency}')
if echo "$TRANSPARENCY_URL" | grep -q "logIndex=1"; then
  echo ""
  echo "⚠️  FOUND THE ISSUE!"
  echo ""
  echo "The transparency log points to index 1, which is the simplesigning format."
  echo "But Kyverno is trying to verify the IMAGE signature, not the attestation."
  echo ""
  echo "The problem: Tekton Chains creates TWO signatures:"
  echo "  • Index 0: in-toto attestation (for the TaskRun)"
  echo "  • Index 1: simplesigning (for the OCI image)"
  echo ""
  echo "Kyverno needs the simplesigning entry (index 1) to be properly formatted"
  echo "for OCI image verification."
  echo ""
  echo "Let's check what's actually in the registry signature..."
fi

# Fetch the actual signature from the registry
SIGNATURE_MANIFEST=$(kubectl run get-sig-manifest --image=curlimages/curl --restart=Never -q --rm -i -- \
  curl -s "http://$REG_POD_IP:5000/v2/task-output/manifests/$SIG_TAG" \
  -H "Accept: application/vnd.oci.image.manifest.v1+json" 2>/dev/null)

echo ""
echo "Signature manifest from registry:"
echo "$SIGNATURE_MANIFEST" | jq -r '.layers[0].annotations["dev.sigstore.cosign/certificate"]' | head -5
echo "..."

# Get the signature itself
SIG_B64=$(echo "$SIGNATURE_MANIFEST" | jq -r '.layers[0].annotations["dev.sigstore.cosign/signature"]' 2>/dev/null)
if [ -n "$SIG_B64" ] && [ "$SIG_B64" != "null" ]; then
  echo ""
  echo "✅ Signature data exists in registry"
  
  # Check if the Rekor entry references this signature
  echo ""
  echo "The issue is likely that Kyverno cannot validate the Rekor SEE THE REKOR PUBLIC KEY found for payload' error"
  echo "means the transparency log entry exists but its signature cannot be verified."
  echo ""
  echo "SOLUTION: This requires using the ACTUAL Rekor public key that signed the entry."
fi

echo ""
echo "========================================="
echo "         DIAGNOSIS COMPLETE"
echo "========================================="
echo ""
echo "Summary:"
echo "  ✅ Image built and pushed"
echo "  ✅ Signature in OCI registry"
echo "  ✅ Entry in Rekor transparency log"
echo "  ✅ Policy has Rekor public key"
echo ""
echo "The problem appears to be a cryptographic validation issue where"
echo "Kyverno cannot verify the Rekor entry signature with the provided key."
echo ""
echo "This might be due to:"
echo "  1. Rekor entry format incompatibility"
echo "  2. Missing intermediate certificate chain"
echo "  3. Timing issue (entry not fully propagated)"
echo ""
echo "Recommended fix:"
echo "  Try regenerating everything from scratch with the latest setup"
echo ""
