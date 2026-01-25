#!/bin/bash
set -e

echo "========================================="
echo "  CREATE KYVERNO POLICY"
echo "========================================="
echo ""

# Get configuration
FULCIO_NS=$(kubectl get pods -A | grep fulcio-server | awk '{print $1}' | head -n 1)
REKOR_NS=$(kubectl get pods -A | grep rekor-server | awk '{print $1}' | head -n 1)
ISSUER_URL=$(kubectl get --raw /.well-known/openid-configuration | jq -r .issuer)
REKOR_URL="http://rekor-server.$REKOR_NS.svc.cluster.local"

echo "Fulcio namespace: $FULCIO_NS"
echo "Rekor namespace:  $REKOR_NS"
echo "OIDC Issuer:      $ISSUER_URL"
echo ""

# Extract certificates and keys
echo "[1/3] Extracting Fulcio CA certificate..."
K8S_CA_CERT=$(kubectl get configmap k8s-ca-cert -n "$FULCIO_NS" -o jsonpath='{.data.ca\.crt}')

if [ -z "$K8S_CA_CERT" ]; then
  echo "❌ Failed to extract CA certificate"
  exit 1
fi
echo "✅ CA certificate extracted"

echo "[2/3] Extracting Rekor public key..."
REKOR_PUB_KEY=$(kubectl run rekor-key-fetch --image=curlimages/curl --restart=Never -q --rm -i -- \
  curl -s "$REKOR_URL/api/v1/log/publicKey" 2>/dev/null)

if [ -z "$REKOR_PUB_KEY" ]; then
  echo "❌ Failed to extract Rekor public key"
  exit 1
fi
echo "✅ Rekor public key extracted"

echo "[3/3] Creating Kyverno policy..."

# Generate policy with proper indentation
python3 <<PYTHON_EOF
ca_cert = """$K8S_CA_CERT"""
rekor_key = """$REKOR_PUB_KEY"""
issuer = "$ISSUER_URL"
rekor_url = "$REKOR_URL"

# Indent CA cert (22 spaces)
indented_ca = "\n".join(["                      " + line for line in ca_cert.strip().splitlines()])

# Indent Rekor key (24 spaces)
indented_rekor = "\n".join(["                        " + line for line in rekor_key.strip().splitlines()])

policy_yaml = f"""apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: enforce-trusted-supply-chain
spec:
  validationFailureAction: Enforce
  background: false
  rules:
    - name: verify-chains-keyless-signature
      match:
        any:
        - resources: {{kinds: [Pod], namespaces: [default]}}
      verifyImages:
        - imageReferences: ["*:5000/task-output*"]
          verifyDigest: true
          required: true
          attestors:
            - entries:
                - keyless:
                    issuer: "{issuer}"
                    subject: "system:serviceaccount:tekton-chains:tekton-chains-controller"
                    rekor:
                      url: "{rekor_url}"
                    roots: |
{indented_ca}
                    ctlog:
                      ignoreSCT: true
                      pubkey: |
{indented_rekor}
"""

with open("/tmp/kyverno-policy.yaml", "w") as f:
    f.write(policy_yaml.strip())

print("✅ Policy file generated")
PYTHON_EOF

# Apply policy
kubectl apply -f /tmp/kyverno-policy.yaml

# Wait for policy to be ready
sleep 5

if kubectl get clusterpolicy enforce-trusted-supply-chain >/dev/null 2>&1; then
  echo "✅ Policy created successfully"
else
  echo "❌ Policy creation failed"
  exit 1
fi

# Restart Kyverno to ensure policy is loaded
echo ""
echo "Restarting Kyverno to load policy..."
kubectl delete pod -n kyverno -l app.kubernetes.io/component=admission-controller --force --grace-period=0 >/dev/null 2>&1
sleep 5
kubectl wait --for=condition=Ready pod -n kyverno -l app.kubernetes.io/component=admission-controller --timeout=90s
sleep 10

echo ""
echo "========================================="
echo "         POLICY READY"
echo "========================================="
echo ""
echo "The following policy has been created:"
echo "  • Name: enforce-trusted-supply-chain"
echo "  • Action: Enforce"
echo "  • Scope: Pods in 'default' namespace"
echo "  • Images: *:5000/task-output*"
echo ""
echo "The policy will:"
echo "  ✓ Allow images signed by Tekton Chains"
echo "  ✓ Verify signatures using Fulcio CA"
echo "  ✓ Check transparency log in Rekor"
echo "  ✗ Block unsigned images"
echo ""
echo "Next: Run ./03-verify.sh to test the policy"
echo "========================================="
