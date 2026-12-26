# A restored API must attach fresh hooks in the branch's token namespace.
"$KUBECTL" run echo --restart=Never --image=local/echo:busybox --command -- /bin/busybox httpd -f -p 8080 -h /etc
"$KUBECTL" expose pod echo --port=80 --target-port=8080
diagnose() {
    "$KUBECTL" get pods -o wide
    cat /state/server.log
}
trap diagnose ERR
"$KUBECTL" wait --for=condition=Ready pod/echo --timeout=10s
"$KUBECTL" run probe --restart=Never --image=local/echo:busybox --command -- /bin/busybox wget -T 5 -qO- http://echo/resolv.conf
"$KUBECTL" wait --for=jsonpath='{.status.phase}'=Succeeded pod/probe --timeout=10s
"$KUBECTL" logs probe | grep -F 'nameserver 10.42.0.1'
