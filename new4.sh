#!/bin/bash
set -e

echo "========================================="
echo "  VERIFY SUPPLY CHAIN SECURITY"
echo "========================================="
echo ""

# Clean up test pods
kubectl delete pod test-signed test-unsigned --ignore-not-found --force --grace-period=0 2>/dev/null || true
sleep 2

# Get signed image reference
if [ -f /tmp/signed-image.txt ]; then
  SIGNED_IMAGE=$(cat /tmp/signed-image.txt)
else
  # Try to find it from TaskRun
  TASKRUN_NAME=$(kubectl get taskrun -l signed=true --sort-by=.metadata.creationTimestamp | tail -n 1 | awk '{print $1}' 2>/dev/null)
  if [ -n "$TASKRUN_NAME" ]; then
    REG_POD_IP=$(kubectl get pods -n kube-system -l kubernetes.io/minikube-addons=registry -o jsonpath='{.items[0].status.podIP}')
    DIGEST=$(kubectl get taskrun "$TASKRUN_NAME" -o jsonpath='{.status.taskResults[?(@.name=="IMAGE_DIGEST")].value}' | tr -d '\n\r ')
    [ -z "$DIGEST" ] && DIGEST=$(kubectl get taskrun "$TASKRUN_NAME" -o jsonpath='{.status.results[?(@.name=="IMAGE_DIGEST")].value}' | tr -d '\n\r ')
    SIGNED_IMAGE="$REG_POD_IP:5000/task-output@$DIGEST"
  else
    echo "❌ No signed image found. Run ./01-create-signed-image.sh first."
    exit 1
  fi
fi

echo "Signed image: $SIGNED_IMAGE"
echo ""

# Test 1: Signed image (should succeed)
echo "Test 1: Deploying SIGNED image"
echo "==============================================="
echo "Expected: ✅ Deployment allowed"
echo ""

TEST1_RESULT="UNKNOWN"
if kubectl run test-signed --image="$SIGNED_IMAGE" --restart=Never 2>&1 | tee /tmp/test1.txt | grep -q "pod/test-signed created"; then
  TEST1_RESULT="PASS"
  echo "✅ PASS: Signed image was allowed"
elif grep -q "admission webhook.*denied" /tmp/test1.txt; then
  TEST1_RESULT="FAIL"
  echo "❌ FAIL: Signed image was blocked"
  echo ""
  echo "Error details:"
  cat /tmp/test1.txt
else
  sleep 3
  if kubectl get pod test-signed >/dev/null 2>&1; then
    TEST1_RESULT="PASS"
    echo "✅ PASS: Signed image was allowed (pod exists)"
  else
    TEST1_RESULT="FAIL"
    echo "❌ FAIL: Deployment failed for unknown reason"
    cat /tmp/test1.txt
  fi
fi

echo ""
echo "Test 2: Deploying UNSIGNED image"
echo "==============================================="
echo "Expected: ❌ Deployment blocked by policy"
echo ""

TEST2_RESULT="UNKNOWN"
if kubectl run test-unsigned --image=alpine:latest --restart=Never 2>&1 | tee /tmp/test2.txt | grep -q "admission webhook.*denied"; then
  TEST2_RESULT="PASS"
  echo "✅ PASS: Unsigned image was blocked"
elif grep -q "pod/test-unsigned created" /tmp/test2.txt; then
  TEST2_RESULT="FAIL"
  echo "❌ FAIL: Unsigned image was allowed (policy not enforcing)"
  kubectl delete pod test-unsigned --force --grace-period=0 2>/dev/null || true
else
  sleep 3
  if kubectl get pod test-unsigned >/dev/null 2>&1; then
    TEST2_RESULT="FAIL"
    echo "❌ FAIL: Unsigned image was allowed"
    kubectl delete pod test-unsigned --force --grace-period=0 2>/dev/null || true
  else
    # Check if it was actually blocked
    if grep -q "denied" /tmp/test2.txt || grep -q "blocked" /tmp/test2.txt; then
      TEST2_RESULT="PASS"
      echo "✅ PASS: Unsigned image was blocked"
    else
      TEST2_RESULT="UNKNOWN"
      echo "⚠️  UNKNOWN: Check details below"
      cat /tmp/test2.txt
    fi
  fi
fi

# Summary
echo ""
echo "========================================="
echo "         VERIFICATION RESULTS"
echo "========================================="
echo ""

if [ "$TEST1_RESULT" = "PASS" ] && [ "$TEST2_RESULT" = "PASS" ]; then
  echo "🎉 SUCCESS! Supply chain security is working!"
  echo ""
  echo "Results:"
  echo "  ✅ Test 1: Signed images are allowed"
  echo "  ✅ Test 2: Unsigned images are blocked"
  echo ""
  echo "Your system is correctly enforcing supply chain security:"
  echo "  • Images built and signed by Tekton Chains → ALLOWED"
  echo "  • Unsigned or untrusted images → BLOCKED"
  echo ""
  echo "Signed pod status:"
  kubectl get pod test-signed 2>/dev/null || echo "Pod may be starting..."
  
elif [ "$TEST1_RESULT" = "FAIL" ] && [ "$TEST2_RESULT" = "PASS" ]; then
  echo "❌ PARTIAL FAILURE"
  echo ""
  echo "Results:"
  echo "  ❌ Test 1: Signed images are being blocked (WRONG)"
  echo "  ✅ Test 2: Unsigned images are blocked (correct)"
  echo ""
  echo "Issue: The policy is enforcing but cannot verify signatures."
  echo ""
  echo "Troubleshooting:"
  echo "  1. Check if the Rekor entry exists:"
  echo "     kubectl logs -l tekton.dev/taskRun=\$(kubectl get taskrun -l signed=true -o name | tail -n1 | cut -d/ -f2) --tail=20"
  echo ""
  echo "  2. Check Kyverno logs:"
  echo "     kubectl logs -n kyverno -l app.kubernetes.io/component=admission-controller --tail=50"
  echo ""
  echo "  3. Verify the policy configuration:"
  echo "     kubectl get clusterpolicy enforce-trusted-supply-chain -o yaml"
  
elif [ "$TEST1_RESULT" = "PASS" ] && [ "$TEST2_RESULT" = "FAIL" ]; then
  echo "❌ PARTIAL FAILURE"
  echo ""
  echo "Results:"
  echo "  ✅ Test 1: Signed images are allowed (correct)"
  echo "  ❌ Test 2: Unsigned images are NOT blocked (WRONG)"
  echo ""
  echo "Issue: Policy exists but is not enforcing on unsigned images."
  echo ""
  echo "Troubleshooting:"
  echo "  1. Check policy action:"
  echo "     kubectl get clusterpolicy enforce-trusted-supply-chain -o jsonpath='{.spec.validationFailureAction}'"
  echo "     (should be: Enforce)"
  echo ""
  echo "  2. Check if policy matches the namespace:"
  echo "     kubectl get clusterpolicy enforce-trusted-supply-chain -o yaml | grep -A5 'match:'"
  
else
  echo "❌ COMPLETE FAILURE"
  echo ""
  echo "Results:"
  echo "  ❌ Test 1: $TEST1_RESULT"
  echo "  ❌ Test 2: $TEST2_RESULT"
  echo ""
  echo "Both tests failed. Check system health:"
  echo "  kubectl get pods -A | grep -v Running"
  echo ""
  echo "Check Kyverno logs:"
  echo "  kubectl logs -n kyverno -l app.kubernetes.io/component=admission-controller --tail=50"
fi

echo ""
echo "========================================="

# Cleanup
kubectl delete pod test-unsigned --ignore-not-found --force --grace-period=0 2>/dev/null || true
