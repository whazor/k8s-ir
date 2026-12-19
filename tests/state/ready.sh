"$KUBECTL" get configmap fixture -o jsonpath='{.metadata.uid}' > uid
test -s uid
