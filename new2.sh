#!/bin/bash
set -e

echo "========================================="
echo "  CREATE SIGNED IMAGE"
echo "========================================="
echo ""

# Get registry IP
REG_POD_IP=$(kubectl get pods -n kube-system -l kubernetes.io/minikube-addons=registry -o jsonpath='{.items[0].status.podIP}')
TARGET_REGISTRY="$REG_POD_IP:5000"

echo "Registry: $TARGET_REGISTRY"
echo ""

# Clean up old TaskRuns
echo "[1/4] Cleaning up old TaskRuns..."
kubectl delete taskrun --all --grace-period=0 --force >/dev/null 2>&1 || true
sleep 2

# Create and run TaskRun
echo "[2/4] Creating TaskRun to build and sign image..."
cat <<EOF | kubectl create -f -
apiVersion: tekton.dev/v1
kind: TaskRun
metadata:
  generateName: build-sign-
  labels:
    signed: "true"
  annotations:
    chains.tekton.dev/payload-type: in-toto
spec:
  serviceAccountName: default
  taskSpec:
    workspaces:
      - name: source
    results:
      - name: IMAGE_URL
      - name: IMAGE_DIGEST
    steps:
      - name: prepare-source
        image: alpine:latest
        command: [sh, -c]
        args:
          - |
            echo 'FROM alpine:latest
            RUN echo "Hello signed world" > /hello.txt
            CMD ["cat", "/hello.txt"]' > /workspace/source/Dockerfile
      - name: build-and-push
        image: gcr.io/kaniko-project/executor:v1.14.0
        command: [/kaniko/executor]
        args:
          - --dockerfile=/workspace/source/Dockerfile
          - --context=/workspace/source
          - --destination=$TARGET_REGISTRY/task-output:latest
          - --insecure
          - --skip-tls-verify
          - --insecure-registry=$TARGET_REGISTRY
          - --digest-file=/workspace/source/digest
      - name: get-digest
        image: alpine:latest
        command: [sh, -c]
        args:
          - |
            if [ -f /workspace/source/digest ]; then
               RAW_DIGEST=\$(cat /workspace/source/digest)
               echo -n "\$RAW_DIGEST" > \$(results.IMAGE_DIGEST.path)
               echo -n "$TARGET_REGISTRY/task-output:latest" > \$(results.IMAGE_URL.path)
            else
               exit 1
            fi
  workspaces:
    - name: source
      emptyDir: {}
EOF

# Wait for TaskRun to complete
echo "[3/4] Waiting for build to complete..."
sleep 5
TASKRUN_NAME=$(kubectl get taskrun -l signed=true --sort-by=.metadata.creationTimestamp | tail -n 1 | awk '{print $1}')

if ! kubectl wait --for=condition=Succeeded taskrun/"$TASKRUN_NAME" --timeout=300s; then
  echo "❌ TaskRun failed!"
  kubectl logs -l tekton.dev/taskRun="$TASKRUN_NAME" -c step-build-and-push --tail=50
  exit 1
fi

# Get image digest
REAL_DIGEST=$(kubectl get taskrun "$TASKRUN_NAME" -o jsonpath='{.status.taskResults[?(@.name=="IMAGE_DIGEST")].value}' | tr -d '\n\r ')
[ -z "$REAL_DIGEST" ] && REAL_DIGEST=$(kubectl get taskrun "$TASKRUN_NAME" -o jsonpath='{.status.results[?(@.name=="IMAGE_DIGEST")].value}' | tr -d '\n\r ')

echo "[4/4] Waiting for Tekton Chains to sign and upload to Rekor..."
REKOR_NS=$(kubectl get pods -A | grep rekor-server | awk '{print $1}' | head -n 1)
REKOR_URL="http://rekor-server.$REKOR_NS.svc.cluster.local"

if [[ "$REAL_DIGEST" == sha256:* ]]; then
  REKOR_HASH="$REAL_DIGEST"
else
  REKOR_HASH="sha256:$REAL_DIGEST"
fi

FOUND=false
for i in {1..30}; do
  REKOR_RESPONSE=$(kubectl run rekor-check-temp --image=curlimages/curl --restart=Never -q --rm -i -- \
    curl -s "$REKOR_URL/api/v1/index/retrieve" -X POST -H "Content-Type: application/json" \
    -d "{\"hash\": \"$REKOR_HASH\"}" 2>/dev/null)
  
  if echo "$REKOR_RESPONSE" | grep -q "\["; then
    FOUND=true
    break
  fi
  echo -n "."
  sleep 5
done
echo ""

if [ "$FOUND" = true ]; then
  echo "✅ Image built and signed successfully!"
else
  echo "⚠️  Image built but signature not yet in Rekor (may take a few more seconds)"
fi

echo ""
echo "========================================="
echo "         IMAGE DETAILS"
echo "========================================="
echo ""
echo "TaskRun: $TASKRUN_NAME"
echo "Image:   $TARGET_REGISTRY/task-output@$REAL_DIGEST"
echo "Digest:  $REAL_DIGEST"
echo ""
echo "Next: Run ./02-create-policy.sh to create verification policy"
echo "========================================="

# Save image reference for next script
echo "$TARGET_REGISTRY/task-output@$REAL_DIGEST" > /tmp/signed-image.txt
