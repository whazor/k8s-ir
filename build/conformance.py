"""Index the pinned e2e binary without contacting a cluster."""
import re
import subprocess
import sys

UPSTREAM_FILES = {
    "dns": ["network/dns.go"],
    "endpointslices": ["network/endpointslice.go"],
    "init": ["common/node/init_container.go"],
    "api_lifecycle": [
        "instrumentation/(core_)?events.go",
        "auth/certificates.go",
        "network/ingressclass.go",
        "apimachinery/(aggregated_)?discovery.go",
        "common/node/runtimeclass.go",
    ],
    "jobs": ["apps/job.go"],
    "lifecycle": ["common/node/lifecycle_hook.go"],
    "subpaths": ["common/node/expansion.go", "storage/subpath.go"],
    "volumes": ["common/storage/.*.go"],
}

UPSTREAM = (r"(server version should find| Discovery should validate|Namespaces .*should (patch|apply)"
         r"|Lease lease API should be available|ServiceAccounts should (run through the lifecycle of a ServiceAccount|update a ServiceAccount|guarantee kube-root-ca)"
         r"|\[sig-apps\] DisruptionController|\[sig-network\] EndpointSlice should create and delete Endpoints"
         r"|\[sig-storage\] EmptyDir wrapper volumes|\[sig-node\] Security Context should support .*RunAsUser"
         r"|\[sig-api-machinery\] (CustomResourceDefinition resources|CustomResourcePublishOpenAPI)"
         r"|\[sig-api-machinery\] AdmissionWebhook "
         r"|\[sig-storage\] (PersistentVolumes CSI Conformance|StorageClasses CSI Conformance"
         r"|CSINodes CSI Conformance|CSIInlineVolumes|CSIStorageCapacity|VolumeAttachment Conformance)"
         r"|\[sig-apps\] Job should delete a job"
         r"|Watchers should|\[sig-node\] (ConfigMap should|Secrets should|PodTemplates should|Containers should"
         r"|Downward API should provide|Variable Expansion should allow (composing|substituting values in a container)"
         r"|Pods should (allow activeDeadlineSeconds|be submitted|be updated|contain environment variables for services"
         r"|delete a collection of pods|get a host IP|patch a pod status|support .*over websockets)"
         r"|Security Context .*should run the container with uid 65534)).*")

cases = {}
seen = set()
groups = {name: [] for name in UPSTREAM_FILES}
groups["upstream"] = []
for line in subprocess.check_output([sys.argv[1], "--list-tests"], text=True).splitlines():
    if "[Conformance]" not in line:
        continue
    match = re.fullmatch(r"\s*k8s.io/kubernetes/test/e2e/([\w/-]+)\.go:(\d+): (.+)", line)
    if not match:
        raise ValueError(f"Unknown upstream test format: {line}")
    path, number, title = match.groups()
    name = path.replace("/", "_") + "_" + number
    if name in cases or title in seen or r"\E" in title:
        raise ValueError(f"Ambiguous upstream case: {line}")
    cases[name] = title
    seen.add(title)
    for group, patterns in UPSTREAM_FILES.items():
        if any(re.search(pattern, path + ".go") for pattern in patterns):
            groups[group].append(name)
    if re.search(UPSTREAM, title):
        groups["upstream"].append(name)

groups["conformance"] = list(cases)
if len(cases) != int(sys.argv[2]) or not all(groups.values()):
    raise ValueError(f"Unexpected conformance inventory: {len(cases)} cases")
print("CASES =", repr(cases))
print("GROUPS =", repr(groups))
