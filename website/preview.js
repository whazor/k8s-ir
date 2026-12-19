const api = "http://127.0.0.1:8080/apis/apps/v1/namespaces/default/deployments";
const app = "http://127.0.0.1:8090";
const workloads = [
  ["postgres", "demo/postgres:17", {tcpSocket: {port: 5432}}],
  ["market", "demo/market:1", {httpGet: {port: 8090, path: "/healthz"}}],
];

const claim = {
  apiVersion: "v1", kind: "PersistentVolumeClaim", metadata: {name: "postgres"},
  spec: {storageClassName: "k8s-ir-browser", accessModes: ["ReadWriteOnce"],
    resources: {requests: {storage: "4Gi"}}},
};
const deployments = workloads.map(([name, image, probe]) => {
  const labels = {app: name};
  const container = {name, image, readinessProbe: {...probe, periodSeconds: 2}};
  const spec = {containers: [container]};
  if (name === "postgres") {
    spec.volumes = [{name: "data", persistentVolumeClaim: {claimName: "postgres"}}];
    container.volumeMounts = [{name: "data", mountPath: "/data/postgres"}];
  }
  return {
    apiVersion: "apps/v1", kind: "Deployment", metadata: {name, labels},
    spec: {
      replicas: 1, strategy: {type: "Recreate"}, selector: {matchLabels: labels},
      template: {metadata: {labels}, spec},
    },
  };
});

export async function deployDemo(vm) {
  for (const resource of [claim, ...deployments]) {
    const url = resource === claim ? "http://127.0.0.1:8080/api/v1/namespaces/default/persistentvolumeclaims" : api;
    const response = await vm.fetch(url, {
      method: "POST", headers: {"Content-Type": "application/json"}, body: JSON.stringify(resource),
    });
    const result = await response.text();
    if (!response.ok) throw Error(`Cannot create ${resource.metadata.name}: ${result}`);
  }
}

export const prepareGuest = `
set -eu
cd /tmp
mkdir -p /opt/k8s
mount -t squashfs -o ro /dev/wdb /opt/k8s
echo 'postgres:x:70:70:PostgreSQL:/tmp:/bin/sh' >> /etc/passwd
echo 'postgres:x:70:' >> /etc/group
grep -q '^/dev/wda /data ext4 rw' /proc/mounts || { echo 'Cannot mount the browser volume' >&2; exit 1; }
mkdir images
mkdir -p /data/postgres
chown 70:70 /data/postgres
# Only on a fresh VM, before any database process can be running.
rm -f /data/postgres/db/postmaster.pid
cat > images/catalog.json <<'CATALOG'
${JSON.stringify({"@browserClaims": {"default/postgres": "/data/postgres"},
  ...Object.fromEntries(workloads.map(([, image]) => [image, {spec: {process: {}, linux: {}}}]))})}
CATALOG
cat > demo.json <<'MANIFEST'
${JSON.stringify({apiVersion: "v1", kind: "List", items: [claim, ...deployments]}, null, 2)}
MANIFEST
`;

export function openPreview(vm, html, origin = app) {
  const frame = document.createElement("iframe");
  frame.setAttribute("sandbox", "allow-scripts allow-forms");
  frame.title = "Market list";
  frame.srcdoc = html;
  // A private port limits the sandboxed document to this app's four routes.
  frame.onload = () => {
    const {port1, port2} = new MessageChannel();
    port1.onmessage = async ({data}) => {
      if (!["/items", "/add", "/toggle", "/remove"].includes(data.path)) return;
      try {
        const options = data.path === "/items" ? {} : {method: "POST", body: String(data.value)};
        const result = await vm.fetch(origin + data.path, options);
        if (!result.ok) throw Error();
        port1.postMessage({items: await result.json()});
      } catch {
        port1.postMessage({error: "Could not reach PostgreSQL. Try again."});
      }
    };
    frame.contentWindow.postMessage("connect", "*", [port2]);
  };
  document.querySelector("#preview").replaceChildren(frame);
}

export async function watchPreview(vm, onProgress) {
  const progress = document.querySelector("#progress");
  try {
    for (let attempt = 0; attempt < 120; attempt++) {
      const response = await vm.fetch(api);
      const {items} = await response.json();
      const waiting = workloads.find(([name]) => !items.some(deployment =>
        deployment.metadata.name === name && deployment.status?.observedGeneration === deployment.metadata.generation &&
        deployment.status.conditions?.some(c => c.type === "Available" && c.status === "True")));
      if (waiting) {
        if (items.length) onProgress(waiting[0] === "postgres" ? 65 : 85);
        progress.textContent = waiting[0] === "postgres" ? "Starting PostgreSQL…" : "Waiting for Market list…";
      } else {
        onProgress(95);
        const health = await vm.fetch(app + "/healthz");
        if (health.ok && await health.text() === "ok") {
          const page = await vm.fetch(app + "/");
          if (page.ok) {
            openPreview(vm, await page.text());
            return true;
          }
        }
      }
      await new Promise(resolve => setTimeout(resolve, 1000));
    }
    throw Error("App startup timed out. Check kubectl get pods and kubectl logs deploy/postgres.");
  } catch (error) {
    progress.textContent = error.message;
    return false;
  }
}
