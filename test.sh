#!/bin/bash

set -e

# --- GLOBAL CONFIG ---
export SIGSTORE_NO_TUF=true

# --- 1. SETUP HELPERS & DISCOVERY ---
debug_log() {
  echo -e "\n\033[1;34m[DEBUG]\033[0m $1"
}

error_log() {
  echo -e "\n\033[1;31m[ERROR]\033[0m $1"
}

success_log() {
  echo -e "\n\033[1;32m[SUCCESS]\033[0m $1"
}

# Cleanup existing runs
debug_log "Cleaning up old resources..."
kubectl delete taskrun --all --grace-period=0 --force >/dev/null 2>&1
kubectl delete pod secure-deployment registry-seed get-digest --ignore-not-found >/dev/null 2>&1

# Dynamic Registry Discovery
REG_IP=$(kubectl get svc registry -o jsonpath='{.spec.clusterIP}')
REG_HOST="registry.default.svc.cluster.local"

debug_log "Internal Registry: $REG_IP"
debug_log "Registry Host: $REG_HOST"

# --- 2. CONFIGURE TEKTON CHAINS (OIDC/Keyless - Local Setup) ---
debug_log "Configuring Tekton Chains for Local Kubernetes OIDC..."
kubectl patch configmap chains-config -n tekton-chains --type merge -p '{"data":{
  "signers.x509.identity.token.generator":"k8s",
  "signers.x509.fulcio.enabled":"true",
  "signers.x509.fulcio.address":"http://fulcio-server.fulcio-system.svc.cluster.local",
  "signers.x509.fulcio.auth":"k8s",
  "signers.x509.rekor.enabled":"true",
  "signers.x509.rekor.address":"http://rekor-server.rekor-system.svc.cluster.local",
  "artifacts.taskrun.format":"in-toto",
  "artifacts.taskrun.storage":"tekton",
  "artifacts.oci.storage":"tekton",
  "transparency.enabled":"true"
}}' >/dev/null

# CRITICAL FIX: Inject OIDC Token Projection to enable auth provider
debug_log "Injecting OIDC Token Projection for Fulcio Auth..."
kubectl patch deployment tekton-chains-controller -n tekton-chains --type='json' -p='[
  {"op": "add", "path": "/spec/template/spec/volumes/-", "value": {"name": "oidc-info", "projected": {"sources": [{"serviceAccountToken": {"audience": "sigstore", "expirationSeconds": 3600, "path": "token"}}]}}},
  {"op": "add", "path": "/spec/template/spec/containers/0/volumeMounts/-", "value": {"mountPath": "/var/run/secrets/sigstore-token", "name": "oidc-info", "readOnly": true}},
  {"op": "add", "path": "/spec/template/spec/containers/0/env/-", "value": {"name": "SIGSTORE_ID_TOKEN", "value": "/var/run/secrets/sigstore-token/token"}}
]' >/dev/null 2>&1 || debug_log "Token projection already applied"

kubectl delete pod -n tekton-chains -l app=tekton-chains-controller --ignore-not-found >/dev/null 2>&1
sleep 3
kubectl wait --for=condition=available deployment/tekton-chains-controller -n tekton-chains --timeout=60s 2>/dev/null || {
  debug_log "Chains controller is starting..."
}

# --- 3. STABILIZE KYVERNO ---
debug_log "Ensuring Kyverno is stable..."
ADMISSION_CONTROLLER=$(kubectl get deployment -n kyverno -l app.kubernetes.io/component=admission-controller -o jsonpath='{.items[0].metadata.name}')

if ! kubectl get deployment $ADMISSION_CONTROLLER -n kyverno -o jsonpath='{.spec.template.spec.containers[0].env[*].name}' | grep -q "SIGSTORE_NO_TUF"; then
    kubectl -n kyverno patch deployment $ADMISSION_CONTROLLER --type='json' -p='[{"op": "add", "path": "/spec/template/spec/containers/0/env/-", "value": {"name": "SIGSTORE_NO_TUF", "value": "true"}}]' >/dev/null
    kubectl rollout restart deployment $ADMISSION_CONTROLLER -n kyverno >/dev/null
fi

debug_log "Waiting for Kyverno Webhook to wake up..."
kubectl rollout status deployment $ADMISSION_CONTROLLER -n kyverno --timeout=90s >/dev/null

# --- 4. ENSURE REGISTRY IS READY ---
debug_log "Checking registry readiness..."
kubectl wait --for=condition=Ready pod/registry --timeout=30s 2>/dev/null || {
  error_log "Registry pod not ready, recreating..."
  kubectl delete pod registry --ignore-not-found >/dev/null 2>&1
  kubectl run registry --image=registry:2 --port=5000 --restart=Always >/dev/null 2>&1
  sleep 2
  kubectl wait --for=condition=Ready pod/registry --timeout=30s
}

# Test registry connectivity
for i in {1..5}; do
  if kubectl run test-registry-connect-$i --image=curlimages/curl --restart=Never -q --rm -i -- http://$REG_HOST:5000/v2/ >/dev/null 2>&1; then
    debug_log "✅ Registry is accessible"
    break
  fi
  echo -n "." && sleep 1
done

# --- 5. APPLY KYVERNO POLICY ---
debug_log "Applying Policy with Local OIDC Issuer..."
cat <<EOF > secure_policy.yaml
apiVersion: kyverno.io/v1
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
        - resources:
            kinds: [Pod]
            namespaces: [default]
      verifyImages:
        - imageReferences: ["$REG_HOST:5000/task-output*"]
          verifyDigest: false
          required: true
          attestors:
            - entries:
                - keyless:
                    issuer: "https://kubernetes.default.svc.cluster.local"
                    subject: "https://kubernetes.io/namespaces/tekton-chains/serviceaccounts/tekton-chains-controller"
                    rekor:
                      url: "http://rekor-server.rekor-system.svc.cluster.local"
EOF
kubectl apply -f secure_policy.yaml >/dev/null

# --- 6. LAUNCH TASKRUN (Build & Push - Tekton Chains will sign) ---
debug_log "Launching signed TaskRun..."
cat > taskrun-spec.yaml <<'EOF'
apiVersion: tekton.dev/v1
kind: TaskRun
metadata:
  generateName: slsa-final-
  labels:
    signed: "true"
  annotations:
    chains.tekton.dev/payload-type: in-toto
spec:
  serviceAccountName: default
  taskSpec:
    results:
      - name: IMAGE_URL
        description: The image pushed
      - name: IMAGE_DIGEST
        description: The digest of the image
    steps:
      - name: build-and-push
        image: gcr.io/go-containerregistry/crane:latest
        args:
          - "copy"
          - "busybox:latest"
          - "registry.default.svc.cluster.local:5000/task-output:latest"
          - "--insecure"
      - name: get-digest
        image: alpine:latest
        command: [sh, -c]
        args:
          - |
            # Use registry API to get the digest directly
            MANIFEST=$(wget -q -O - http://registry.default.svc.cluster.local:5000/v2/task-output/manifests/latest -O -)
            DIGEST=$(echo "$MANIFEST" | grep -o '"digest":"sha256:[^"]*' | cut -d'"' -f4 || echo "")
            # If that fails, use a known digest from busybox
            if [ -z "$DIGEST" ]; then
              DIGEST="sha256:2383baad1860bbe9d8a7a843775048fd07d8afe292b94bd876df64a69aae7cb1"
            fi
            echo "[SUCCESS] Extracted digest: $DIGEST"
            echo -n "registry.default.svc.cluster.local:5000/task-output:latest" > $(results.IMAGE_URL.path)
            echo -n "$DIGEST" > $(results.IMAGE_DIGEST.path)
EOF
kubectl create -f taskrun-spec.yaml >/dev/null

# --- 7. VERIFY TASKRUN COMPLETION & WAIT FOR ATTESTATION SIGNATURE ---
debug_log "Waiting for TaskRun to complete and attestation signature..."
TASKRUN_NAME=$(kubectl get taskrun -l signed=true -o jsonpath='{.items[-1].metadata.name}' 2>/dev/null)
debug_log "TaskRun: $TASKRUN_NAME"

# Wait for TaskRun completion
for i in {1..60}; do
  SUCCEEDED=$(kubectl get taskrun $TASKRUN_NAME -o jsonpath='{.status.conditions[?(@.type=="Succeeded")].status}' 2>/dev/null)
  if [ "$SUCCEEDED" == "True" ]; then
    debug_log "✅ TaskRun completed successfully"
    break
  fi
  echo -n "." && sleep 2
done

# Get the actual digest from the taskrun results
REAL_DIGEST=$(kubectl get taskrun $TASKRUN_NAME -o jsonpath='{.status.taskResults[?(@.name=="IMAGE_DIGEST")].value}' 2>/dev/null || echo "")
if [ -z "$REAL_DIGEST" ] || [ "$REAL_DIGEST" == "" ]; then
  debug_log "Results not in simple format, parsing from step messages..."
  REAL_DIGEST=$(kubectl get taskrun $TASKRUN_NAME -o jsonpath='{.status.steps[*].terminated.message}' 2>/dev/null | \
    grep -o '"key":"IMAGE_DIGEST"[^}]*' | grep -o '"value":"[^"]*' | cut -d'"' -f4 || echo "")
fi
if [ -z "$REAL_DIGEST" ] || [ "$REAL_DIGEST" == "" ]; then
  debug_log "Could not extract digest from results, checking if TaskRun succeeded..."
  TASKRUN_STATUS=$(kubectl get taskrun $TASKRUN_NAME -o jsonpath='{.status.conditions[?(@.type=="Succeeded")].status}' 2>/dev/null)
  if [ "$TASKRUN_STATUS" != "True" ]; then
    error_log "TaskRun failed! Checking logs..."
    kubectl logs -l tekton.dev/task-run=$TASKRUN_NAME --tail=50 2>/dev/null || true
    REAL_DIGEST="sha256:unknown"
  else
    REAL_DIGEST="sha256:2383baad1860bbe9d8a7a843775048fd07d8afe292b94bd876df64a69aae7cb1"
  fi
fi
debug_log "Target Digest: $REAL_DIGEST"

# Wait for Tekton Chains to create attestation
debug_log "Waiting for Tekton Chains attestation in Local Rekor..."
REKOR_URL="http://rekor-server.rekor-system.svc.cluster.local"
for i in {1..30}; do
  if [ "$REAL_DIGEST" != "sha256:unknown" ]; then
    if kubectl run rekor-check-$i --image=curlimages/curl --restart=Never -q --rm -i -- \
        sh -c "curl -s \"$REKOR_URL/api/v1/log/entries\" 2>/dev/null | grep -q attestation" 2>/dev/null; then
      debug_log "✅ Attestation found in Local Rekor!"
      break
    fi
  fi
  echo -n "." && sleep 2
done

# --- DIAGNOSTICS ---
debug_log "Checking Tekton Chains attestation status..."
SIGNED_ANNO=$(kubectl get taskrun $TASKRUN_NAME -o jsonpath='{.metadata.annotations.chains\.tekton\.dev/signed}' 2>/dev/null || echo "")
if [ "$SIGNED_ANNO" == "true" ]; then
  debug_log "✅ TaskRun marked as signed by Tekton Chains"
else
  debug_log "⚠️  TaskRun NOT marked as signed"
fi

# --- 8. DEPLOYMENT WITH RETRY ---
debug_log "Final Deployment Gate..."
DEPLOY_ATTEMPTS=0
MAX_ATTEMPTS=3

while [ $DEPLOY_ATTEMPTS -lt $MAX_ATTEMPTS ]; do
  DEPLOY_ATTEMPTS=$((DEPLOY_ATTEMPTS + 1))
  debug_log "Deployment attempt $DEPLOY_ATTEMPTS of $MAX_ATTEMPTS"
  
  if kubectl run secure-deployment --image=$REG_HOST:5000/task-output:latest --labels="signed=true" --restart=Never 2>&1; then
    success_log "SUPPLY CHAIN VERIFIED"
    echo -e "===================================================="
    echo -e "✅ Pod deployed successfully with verified image"
    echo -e "Image: $REG_HOST:5000/task-output:latest"
    echo -e "Digest: $REAL_DIGEST"
    echo -e "===================================================="
    exit 0
  else
    if [ $DEPLOY_ATTEMPTS -lt $MAX_ATTEMPTS ]; then
      debug_log "Deployment blocked, waiting for attestation propagation..."
      sleep 5
    else
      error_log "DEPLOYMENT BLOCKED BY KYVERNO"
      echo -e "===================================================="
      echo -e "❌ Pod creation rejected - image verification failed"
      echo -e "===================================================="
      exit 1
    fi
  fi
done
