#!/bin/bash
set -e

echo "========================================="
echo "  COMPREHENSIVE SUPPLY CHAIN SETUP"
echo "========================================="
echo ""
echo "This script will set up a complete supply chain security stack:"
echo "  • Minikube registry"
echo "  • Sigstore (Fulcio + Rekor)"
echo "  • Tekton Pipelines + Chains"
echo "  • Kyverno policy engine"
echo ""

# Helper functions
debug_log() {
  echo -e "\n\033[1;34m[STEP]\033[0m $1"
}

success_log() {
  echo -e "\033[1;32m[✓]\033[0m $1"
}

error_log() {
  echo -e "\033[1;31m[✗]\033[0m $1"
}

wait_for_pods() {
  local namespace=$1
  local label=$2
  local timeout=${3:-120}
  
  debug_log "Waiting for pods in $namespace with label $label..."
  if kubectl wait --for=condition=Ready pod -l "$label" -n "$namespace" --timeout="${timeout}s" 2>/dev/null; then
    success_log "Pods ready in $namespace"
    return 0
  else
    error_log "Timeout waiting for pods in $namespace"
    return 1
  fi
}

# =============================================================================
# PHASE 1: INFRASTRUCTURE
# =============================================================================

debug_log "PHASE 1: Setting up infrastructure"
echo "-------------------------------------------"

# Check if Minikube is running
if ! minikube status >/dev/null 2>&1; then
  error_log "Minikube is not running. Please start it with: minikube start"
  exit 1
fi
success_log "Minikube is running"

# Enable registry addon
if ! kubectl get pods -n kube-system -l kubernetes.io/minikube-addons=registry 2>/dev/null | grep -q Running; then
  debug_log "Enabling Minikube registry addon..."
  minikube addons enable registry
  sleep 10
  wait_for_pods "kube-system" "kubernetes.io/minikube-addons=registry" 60
else
  success_log "Minikube registry already running"
fi

# Get registry IP
REG_POD_IP=$(kubectl get pods -n kube-system -l kubernetes.io/minikube-addons=registry -o jsonpath='{.items[0].status.podIP}')
success_log "Registry IP: $REG_POD_IP"

# =============================================================================
# PHASE 2: KYVERNO (CLEAN INSTALL)
# =============================================================================

debug_log "PHASE 2: Installing/Verifying Kyverno"
echo "-------------------------------------------"

# Check if Kyverno exists and is healthy
KYVERNO_HEALTHY=false
if kubectl get namespace kyverno >/dev/null 2>&1; then
  if kubectl get deployment kyverno-admission-controller -n kyverno >/dev/null 2>&1; then
    # Check if it's actually working
    if kubectl get pods -n kyverno -l app.kubernetes.io/component=admission-controller --field-selector=status.phase=Running 2>/dev/null | grep -q Running; then
      KYVERNO_HEALTHY=true
      success_log "Kyverno is already installed and healthy"
    fi
  fi
fi

if [ "$KYVERNO_HEALTHY" = false ]; then
  debug_log "Installing fresh Kyverno..."
  
  # Clean up any broken installation
  helm uninstall kyverno -n kyverno 2>/dev/null || true
  kubectl delete namespace kyverno --wait=false 2>/dev/null || true
  sleep 5
  
  # Wait for namespace to be fully deleted
  while kubectl get namespace kyverno >/dev/null 2>&1; do
    echo -n "."
    sleep 2
  done
  echo ""
  
  # Add Kyverno repo if not exists
  if ! helm repo list | grep -q kyverno; then
    helm repo add kyverno https://kyverno.github.io/kyverno/
  fi
  helm repo update
  
  # Install Kyverno with proper configuration
  helm install kyverno kyverno/kyverno -n kyverno --create-namespace \
    --set admissionController.replicas=1 \
    --set backgroundController.replicas=1 \
    --set cleanupController.replicas=1 \
    --set reportsController.replicas=1 \
    --wait --timeout=300s
  
  success_log "Kyverno installed"
fi

# Wait for Kyverno to be fully ready
wait_for_pods "kyverno" "app.kubernetes.io/component=admission-controller" 120
sleep 10

# Verify webhook is responding
debug_log "Verifying Kyverno webhook..."
WEBHOOK_READY=false
for i in {1..10}; do
  if kubectl run kyverno-test --image=nginx:alpine --restart=Never --dry-run=client -o yaml | kubectl apply --dry-run=server -f - >/dev/null 2>&1; then
    WEBHOOK_READY=true
    break
  fi
  echo -n "."
  sleep 3
done
echo ""

if [ "$WEBHOOK_READY" = true ]; then
  success_log "Kyverno webhook is responding"
else
  error_log "Kyverno webhook not responding - may need manual intervention"
  error_log "Check: kubectl logs -n kyverno -l app.kubernetes.io/component=admission-controller"
  exit 1
fi

# =============================================================================
# PHASE 3: SIGSTORE STACK
# =============================================================================

debug_log "PHASE 3: Installing Sigstore stack"
echo "-------------------------------------------"

# Add Sigstore repo
if ! helm repo list | grep -q sigstore; then
  helm repo add sigstore https://sigstore.github.io/helm-charts
fi
helm repo update

# Check if Sigstore is already installed
if helm list -n sigstore 2>/dev/null | grep -q scaffold; then
  success_log "Sigstore already installed"
else
  debug_log "Installing Sigstore (Fulcio + Rekor)..."
  helm upgrade --install scaffold sigstore/scaffold \
    -n sigstore --create-namespace \
    --set copy-secrets.enabled=true \
    --wait --timeout=600s
  
  success_log "Sigstore installed"
fi

# Wait for Sigstore components
wait_for_pods "fulcio-system" "app.kubernetes.io/name=fulcio" 120
wait_for_pods "rekor-system" "app.kubernetes.io/name=rekor" 120

FULCIO_NS="fulcio-system"
REKOR_NS="rekor-system"

# Patch Fulcio to remove GCP dependencies
kubectl patch deployment fulcio-server -n "$FULCIO_NS" --type='json' -p='[
  {"op": "remove", "path": "/spec/template/spec/initContainers"}
]' 2>/dev/null || true

success_log "Sigstore stack ready"

# =============================================================================
# PHASE 4: TEKTON PIPELINES + CHAINS
# =============================================================================

debug_log "PHASE 4: Installing Tekton Pipelines + Chains"
echo "-------------------------------------------"

# Install Tekton Pipelines
if kubectl get namespace tekton-pipelines >/dev/null 2>&1; then
  success_log "Tekton Pipelines already installed"
else
  debug_log "Installing Tekton Pipelines..."
  kubectl apply -f https://storage.googleapis.com/tekton-releases/pipeline/latest/release.yaml
  wait_for_pods "tekton-pipelines" "app=tekton-pipelines-controller" 120
  success_log "Tekton Pipelines installed"
fi

# Install Tekton Chains
if kubectl get namespace tekton-chains >/dev/null 2>&1; then
  success_log "Tekton Chains already installed"
else
  debug_log "Installing Tekton Chains..."
  kubectl apply -f https://storage.googleapis.com/tekton-releases/chains/latest/release.yaml
  wait_for_pods "tekton-chains" "app=tekton-chains-controller" 120
  success_log "Tekton Chains installed"
fi

# =============================================================================
# PHASE 5: CONFIGURE FULCIO + CHAINS + REKOR
# =============================================================================

debug_log "PHASE 5: Configuring Sigstore integration"
echo "-------------------------------------------"

# Get cluster configuration
ISSUER_URL=$(kubectl get --raw /.well-known/openid-configuration | jq -r .issuer)
TOKEN_AUD="sigstore"
FULCIO_CM="fulcio-server-config"

success_log "Cluster OIDC Issuer: $ISSUER_URL"

# Extract Kubernetes CA certificate
debug_log "Extracting Kubernetes CA certificate..."
K8S_CA_CERT=$(kubectl config view --raw --minify --flatten -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d)

if [ -z "$K8S_CA_CERT" ]; then
  error_log "Failed to extract CA certificate"
  exit 1
fi

kubectl create configmap k8s-ca-cert --from-literal=ca.crt="$K8S_CA_CERT" -n "$FULCIO_NS" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null 2>&1

success_log "CA certificate configured"

# Configure RBAC for Tekton Chains
debug_log "Configuring RBAC for Tekton Chains..."

cat <<EOF | kubectl apply -f -
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: tekton-chains-token-creator
rules:
- apiGroups: [""]
  resources: ["serviceaccounts", "serviceaccounts/token"]
  verbs: ["create", "get"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: tekton-chains-token-creator-binding
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: tekton-chains-token-creator
subjects:
- kind: ServiceAccount
  name: tekton-chains-controller
  namespace: tekton-chains
EOF

kubectl create clusterrolebinding fulcio-oidc-discovery \
  --clusterrole=system:service-account-issuer-discovery \
  --group=system:unauthenticated \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null 2>&1

success_log "RBAC configured"

# Configure Fulcio
debug_log "Configuring Fulcio..."

FULCIO_DEPLOY=$(kubectl get deploy -n "$FULCIO_NS" -l app.kubernetes.io/name=fulcio -o jsonpath='{.items[0].metadata.name}')

# Mount CA certificate
kubectl patch deployment "$FULCIO_DEPLOY" -n "$FULCIO_NS" --type='json' -p='[
  {"op": "add", "path": "/spec/template/spec/volumes/-", "value": {"name": "k8s-ca", "configMap": {"name": "k8s-ca-cert"}}},
  {"op": "add", "path": "/spec/template/spec/containers/0/volumeMounts/-", "value": {"mountPath": "/etc/ssl/certs/k8s-ca", "name": "k8s-ca", "readOnly": true}},
  {"op": "add", "path": "/spec/template/spec/containers/0/env/-", "value": {"name": "SSL_CERT_FILE", "value": "/etc/ssl/certs/k8s-ca/ca.crt"}}
]' 2>/dev/null || true

# Update Fulcio config
FULCIO_CONFIG_JSON=$(cat <<JSONEOF | jq -c .
{
  "OIDCIssuers": {
    "$ISSUER_URL": {
      "IssuerURL": "$ISSUER_URL",
      "ClientID": "sigstore",
      "Type": "kubernetes",
      "InsecureSkipVerify": true
    }
  }
}
JSONEOF
)

kubectl create configmap "$FULCIO_CM" -n "$FULCIO_NS" \
  --from-literal=config.json="$FULCIO_CONFIG_JSON" \
  -o yaml --dry-run=client | kubectl apply -f - >/dev/null 2>&1

success_log "Fulcio configured"

# Configure Tekton Chains
debug_log "Configuring Tekton Chains..."

kubectl patch configmap chains-config -n tekton-chains --type merge -p "{\"data\":{
  \"signers.x509.identity.token.generator\":\"k8s\",
  \"signers.x509.identity.token.audience\":\"$TOKEN_AUD\",
  \"signers.x509.fulcio.enabled\":\"true\",
  \"signers.x509.fulcio.address\":\"http://fulcio-server.$FULCIO_NS.svc.cluster.local\",
  \"signers.x509.fulcio.auth\":\"k8s\",
  \"signers.x509.rekor.enabled\":\"true\",
  \"signers.x509.rekor.address\":\"http://rekor-server.$REKOR_NS.svc.cluster.local\",
  \"artifacts.taskrun.format\":\"in-toto\",
  \"artifacts.taskrun.storage\":\"tekton\",
  \"artifacts.oci.storage\":\"oci\",
  \"artifacts.oci.format\":\"simplesigning\",
  \"storage.oci.repository.insecure\":\"true\",
  \"transparency.enabled\":\"true\",
  \"transparency.url\":\"http://rekor-server.$REKOR_NS.svc.cluster.local\"
}}"

# Inject OIDC token projection
CON_IDX=$(kubectl get deployment tekton-chains-controller -n tekton-chains -o json | \
  jq -r '.spec.template.spec.containers | map(.name) | index("tekton-chains-controller")')
if [ "$CON_IDX" = "null" ] || [ -z "$CON_IDX" ]; then
  CON_IDX=0
fi

kubectl patch deployment tekton-chains-controller -n tekton-chains --type='json' -p="[
  {\"op\": \"add\", \"path\": \"/spec/template/spec/volumes/-\", \"value\": {\"name\": \"oidc-info\", \"projected\": {\"sources\": [{\"serviceAccountToken\": {\"audience\": \"$TOKEN_AUD\", \"expirationSeconds\": 3600, \"path\": \"oidc-token\"}}]}}},
  {\"op\": \"add\", \"path\": \"/spec/template/spec/containers/$CON_IDX/volumeMounts/-\", \"value\": {\"mountPath\": \"/var/run/sigstore/cosign\", \"name\": \"oidc-info\", \"readOnly\": true}},
  {\"op\": \"add\", \"path\": \"/spec/template/spec/containers/$CON_IDX/env/-\", \"value\": {\"name\": \"SIGSTORE_ID_TOKEN\", \"value\": \"/var/run/sigstore/cosign/oidc-token\"}}
]" 2>/dev/null || true

success_log "Tekton Chains configured"

# Restart components to apply configuration
debug_log "Restarting components..."
kubectl delete pods -n "$FULCIO_NS" -l app.kubernetes.io/name=fulcio --force --grace-period=0 >/dev/null 2>&1 || true
kubectl delete pod -n tekton-chains -l app=tekton-chains-controller --force --grace-period=0 >/dev/null 2>&1 || true

wait_for_pods "$FULCIO_NS" "app.kubernetes.io/name=fulcio" 120
wait_for_pods "tekton-chains" "app=tekton-chains-controller" 120
sleep 10

success_log "Components restarted and ready"

# =============================================================================
# PHASE 6: VERIFICATION
# =============================================================================

debug_log "PHASE 6: Verifying installation"
echo "-------------------------------------------"

# Check all components
ERRORS=0

if ! kubectl get pods -n kyverno -l app.kubernetes.io/component=admission-controller --field-selector=status.phase=Running | grep -q Running; then
  error_log "Kyverno admission controller not running"
  ERRORS=$((ERRORS + 1))
else
  success_log "Kyverno: OK"
fi

if ! kubectl get pods -n "$FULCIO_NS" -l app.kubernetes.io/name=fulcio --field-selector=status.phase=Running | grep -q Running; then
  error_log "Fulcio not running"
  ERRORS=$((ERRORS + 1))
else
  success_log "Fulcio: OK"
fi

if ! kubectl get pods -n "$REKOR_NS" -l app.kubernetes.io/name=rekor --field-selector=status.phase=Running | grep -q Running; then
  error_log "Rekor not running"
  ERRORS=$((ERRORS + 1))
else
  success_log "Rekor: OK"
fi

if ! kubectl get pods -n tekton-chains -l app=tekton-chains-controller --field-selector=status.phase=Running | grep -q Running; then
  error_log "Tekton Chains not running"
  ERRORS=$((ERRORS + 1))
else
  success_log "Tekton Chains: OK"
fi

if ! kubectl get pods -n tekton-pipelines -l app=tekton-pipelines-controller --field-selector=status.phase=Running | grep -q Running; then
  error_log "Tekton Pipelines not running"
  ERRORS=$((ERRORS + 1))
else
  success_log "Tekton Pipelines: OK"
fi

echo ""
echo "========================================="
echo "         SETUP SUMMARY"
echo "========================================="
echo ""

if [ $ERRORS -eq 0 ]; then
  success_log "All components installed successfully!"
  echo ""
  echo "Environment ready:"
  echo "  ✓ Minikube registry at $REG_POD_IP:5000"
  echo "  ✓ Kyverno policy engine"
  echo "  ✓ Sigstore (Fulcio + Rekor)"
  echo "  ✓ Tekton Pipelines + Chains"
  echo ""
  echo "Next steps:"
  echo "  1. Run: bash ./01-create-signed-image.sh"
  echo "     This will build and sign an image"
  echo ""
  echo "  2. Run: bash ./02-create-policy.sh"
  echo "     This will create the verification policy"
  echo ""
  echo "  3. Run: bash ./03-verify.sh"
  echo "     This will test the complete supply chain"
  echo ""
else
  error_log "$ERRORS component(s) failed to install"
  echo ""
  echo "Please check the logs for failed components:"
  echo "  kubectl get pods -A | grep -v Running"
  echo ""
  exit 1
fi

echo "========================================="
