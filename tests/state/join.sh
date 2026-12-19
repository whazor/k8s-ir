test "$("$KUBECTL" get configmap fixture -o jsonpath='{.metadata.uid}')" = "$(cat uid)"
"$KUBECTL" patch configmap fixture --type=merge -p '{"data":{"value":"joined"}}'
