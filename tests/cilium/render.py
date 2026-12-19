"""Render upstream CLI and Flux parameters before booting the guest."""

import json
import sys
from pathlib import Path

import yaml

case, results = sys.argv[1:3]
actions = [] if results == "-" else json.loads(Path(results).read_text())[case]
assert results == "-" or actions
manifests = []
for path in sys.argv[3:]:
    source = Path(path).read_text()
    for template, value in {
        "{{.ClusterNameLocal}}": "default",
        "{{.ExternalTarget}}": "github.com",
        '{{trimSuffix .ExternalTarget "."}}': "github.com",
        "${APP_DNS_AUTHENTIK}": "auth.test",
        "${IP_VLAN_IOT_CIDR}": "192.0.2.0/24",
        "${PG_APP_NAME}": "example",
        "${PG_APP_NS}": "db",
    }.items():
        source = source.replace(template, value)
    for policy in yaml.safe_load_all(source):
        if not policy:
            continue
        name = policy["metadata"]["name"]
        selected = {
            "envoy": ["ingress-from-envoy-internal"],
            "authentik": ["authentik", "authentik-oidc-in-cluster"],
            "metrics": ["llmkube-models"],
            "postgres": ["apps-to-pg-example", "pg-example-cnpg"],
            "egress": ["labelled-allow-egress-" + x for x in ("github", "discord", "cloudflare-r2", "iot")]
            + ["cluster-default-kube-dns-egress-l7"],
        }.get(case)
        if selected is None or name in selected:
            manifests.append(policy)
assert manifests
json.dump([case, manifests, actions], sys.stdout)
