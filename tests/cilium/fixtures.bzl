"""Upstream connectivity fixtures and provider policies, pinned by content."""

UPSTREAM = [
    "client-egress-to-echo",
    "client-egress-to-echo-expression",
    "client-egress-to-echo-deny",
    "client-egress-l7-http-method",
    "echo-ingress-from-other-client",
    "echo-ingress-from-other-client-deny",
    "echo-ingress-l7-http",
    "deny-all-ingress",
    "allow-ingress-specific-ns-ccnp",
    "client-egress-only-dns",
    "client-egress-to-fqdns",
]

SOURCES = {
    "allow-all-ingress": (
        "cilium/cilium-cli/v0.20.3/vendor/github.com/cilium/cilium/cilium-cli/connectivity/builder/manifests/allow-all-ingress.yaml",
        "8027b32643620cd35435bc29046cb80fe378da41ff128690045e13840451067a",
    ),
    "envoy": (
        "JJGadgets/Biohazard/7df4168b31ce641dc36e2b016167b5b595734fb3/kube/deploy/core/ingress/envoy-gateway/app/netpol.yaml",
        "6d9c41b66afb378c15dab156b6e9890449d5f96f89134c2231b3dc7420d5906b",
    ),
    "client-egress-to-echo": (
        "cilium/cilium-cli/v0.20.3/vendor/github.com/cilium/cilium/cilium-cli/connectivity/builder/manifests/client-egress-to-echo.yaml",
        "c5ee1fc83b7c20fd950a1848be178d9e8e830cc405df08777429862b5d449682",
    ),
    "client-egress-to-echo-expression": (
        "cilium/cilium-cli/v0.20.3/vendor/github.com/cilium/cilium/cilium-cli/connectivity/builder/manifests/client-egress-to-echo-expression.yaml",
        "1b68752d02fa7af5e1332b4276c40c5093c092fff5121038604084d1a8ade56d",
    ),
    "client-egress-to-echo-deny": (
        "cilium/cilium-cli/v0.20.3/vendor/github.com/cilium/cilium/cilium-cli/connectivity/builder/manifests/client-egress-to-echo-deny.yaml",
        "b958a37c168330185e2259fc9e7a36046f4ffe57eec5bb63932f93e5093920a2",
    ),
    "client-egress-l7-http-method": (
        "cilium/cilium-cli/v0.20.3/vendor/github.com/cilium/cilium/cilium-cli/connectivity/builder/manifests/client-egress-l7-http-method.yaml",
        "bda26a13140af75b84620b9ed8727ea37ecccc9262804f39de789091f1e426c1",
    ),
    "echo-ingress-from-other-client": (
        "cilium/cilium-cli/v0.20.3/vendor/github.com/cilium/cilium/cilium-cli/connectivity/builder/manifests/echo-ingress-from-other-client.yaml",
        "00610f2bd76c39423f55b11281242b1a39621e8a8e824529238f70013b8a66ae",
    ),
    "echo-ingress-from-other-client-deny": (
        "cilium/cilium-cli/v0.20.3/vendor/github.com/cilium/cilium/cilium-cli/connectivity/builder/manifests/echo-ingress-from-other-client-deny.yaml",
        "3104631e2ecf955ca462d11322fb0da395d264d2afe3d4dd0a57f16d56106a69",
    ),
    "echo-ingress-l7-http": (
        "cilium/cilium-cli/v0.20.3/vendor/github.com/cilium/cilium/cilium-cli/connectivity/builder/manifests/echo-ingress-l7-http.yaml",
        "efeb4bef874a7d0081a7213c825b21600efc03aab6af13b44b2594d05cb2769d",
    ),
    "deny-all-ingress": (
        "cilium/cilium-cli/v0.20.3/vendor/github.com/cilium/cilium/cilium-cli/connectivity/builder/manifests/deny-all-ingress.yaml",
        "c5bdd674c37f7f7861ecd8442875eee36207de94fd9b055b208e8e63a1f593a7",
    ),
    "allow-ingress-specific-ns-ccnp": (
        "cilium/cilium-cli/v0.20.3/vendor/github.com/cilium/cilium/cilium-cli/connectivity/builder/manifests/allow-ingress-specific-ns-ccnp.yaml",
        "56d9eaf0a2ad165242f4a65be13fb649706ac02405a4fbdbe8c1e7a1e08b3424",
    ),
    "client-egress-only-dns": (
        "cilium/cilium-cli/v0.20.3/vendor/github.com/cilium/cilium/cilium-cli/connectivity/builder/manifests/client-egress-only-dns.yaml",
        "c3b5aeda4a325625c89e93d63dcb872a606911ec0c72b1faa9df4bfa0cf831c2",
    ),
    "client-egress-to-fqdns": (
        "cilium/cilium-cli/v0.20.3/vendor/github.com/cilium/cilium/cilium-cli/connectivity/builder/manifests/client-egress-to-fqdns.yaml",
        "350d36eee5c25380819b764123d3b613c4aadf42124a314274cf05ea0b9e23ad",
    ),
    "authentik": (
        "JJGadgets/Biohazard/7df4168b31ce641dc36e2b016167b5b595734fb3/kube/deploy/apps/authentik/app/netpol.yaml",
        "0ede9f6af9f379d9ec83a6efd315fc7861e33e1b668ecb5c0c14b2783fe0c6aa",
    ),
    "openclaw": (
        "JJGadgets/Biohazard/7df4168b31ce641dc36e2b016167b5b595734fb3/kube/deploy/apps/openclaw/app/netpol.yaml",
        "926c3895184fdf2be68df1f5dff8c3204f0da5c9795b12fba57fe874a081ca65",
    ),
    "llmkube": (
        "JJGadgets/Biohazard/7df4168b31ce641dc36e2b016167b5b595734fb3/kube/deploy/apps/llmkube/app/netpol.yaml",
        "6134f69ea212616203b143753dabfa9ca52b8c0742e65e8cd67912819f21f8b0",
    ),
    "postgres": (
        "JJGadgets/Biohazard/7df4168b31ce641dc36e2b016167b5b595734fb3/kube/deploy/core/db/pg/clusters/template/netpol.yaml",
        "4fa069085815c90620112d61915d5419cb62fa26ce717504b6906a0c2f796dfc",
    ),
    "egress": (
        "JJGadgets/Biohazard/7df4168b31ce641dc36e2b016167b5b595734fb3/kube/deploy/core/_networking/cilium/netpols/labelled-allow-egress.yaml",
        "a808e441117fe08152dafdcb18e546a441af4d0c88fb566afe24a49631c133ea",
    ),
    "dns": (
        "JJGadgets/Biohazard/7df4168b31ce641dc36e2b016167b5b595734fb3/kube/deploy/core/_networking/cilium/netpols/cluster-default-kube-dns.yaml",
        "1106a1ec18a85254587412959187dc4872d399b077307997da6478a3d3bf424e",
    ),
}

EXPECTATIONS = {
    "client_egress_to_echo_deny": "75046657ac300d9d0d9f50da41209825604ed7c560a4eac567e4b8743c7de67f",
    "echo_ingress_from_other_client_deny": "64a8a0f4bb8d23bb1d47fb646d7cb6d92156ceca7b624924977fd58b8857ee76",
    "echo_ingress": "de3a0d0038fd65c2602668c72dacdabfa8ccd891c9ad0171359d2064698c980f",
    "echo_ingress_l7": "74b282f10953cef2eedb84ab6d9c4e6cfd6512419b7675a18bb6655ba105b970",
    "client_egress_l7_method": "64a3d7cc7b01f374f720ad6d327bfa56cbfbb13bab064a373024a5143eb707b7",
}

def _fixtures(ctx):
    for name, (path, sha) in SOURCES.items():
        ctx.download("https://raw.githubusercontent.com/" + path, name + ".yaml", sha256 = sha)
    prefix = "https://raw.githubusercontent.com/cilium/cilium-cli/v0.20.3/vendor/github.com/cilium/cilium/cilium-cli/connectivity/builder/"
    for name, sha in EXPECTATIONS.items():
        ctx.download(prefix + name + ".go", name + ".go", sha256 = sha)
    ctx.file("BUILD.bazel", 'exports_files(glob(["*.yaml", "*.go"]))')

policy_fixtures = repository_rule(implementation = _fixtures)
