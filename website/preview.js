const api = "http://127.0.0.1:8080/api/v1/namespaces/default/pods";
const app = "http://127.0.0.1:8090";
const workloads = [
  ["postgres", "demo/postgres:17", {tcpSocket: {port: 5432}}],
  ["market", "demo/market:1", {httpGet: {port: 8090, path: "/healthz"}}],
];

export const unpackGuest = `
set -eu
cd /tmp
tar xf -
echo 'postgres:x:70:70:PostgreSQL:/tmp:/bin/sh' >> /etc/passwd
echo 'postgres:x:70:' >> /etc/group
mkdir data images
chown 70:70 data
cat > images/catalog.json <<'CATALOG'
${JSON.stringify(Object.fromEntries(workloads.map(([, image]) => [image, {spec: {process: {}, linux: {}}}])))}
CATALOG
`;

function openPreview(vm, html) {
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
        const result = await vm.fetch(app + data.path, options);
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

export async function deploy(vm) {
  const progress = document.querySelector("#progress");
  try {
    for (const [name, image, probe] of workloads) {
      const pod = {
        apiVersion: "v1", kind: "Pod", metadata: {name},
        spec: {containers: [{name, image, readinessProbe: {...probe, periodSeconds: 2}}]},
      };
      const result = await vm.fetch(api, {method: "POST", headers: {"Content-Type": "application/json"},
        body: JSON.stringify(pod)});
      if (!result.ok) throw Error("Cannot start " + name + ": " + await result.text());
    }
    for (let attempt = 0; attempt < 120; attempt++) {
      const response = await vm.fetch(api);
      const {items} = await response.json();
      const waiting = workloads.find(([name]) => !items.some(pod =>
        pod.metadata.name === name && pod.status?.conditions?.some(c => c.type === "Ready" && c.status === "True")));
      if (waiting) {
        progress.textContent = waiting[0] === "postgres" ? "Starting PostgreSQL…" : "Waiting for Market list…";
      } else {
        const health = await vm.fetch(app + "/healthz");
        if (health.ok && await health.text() === "ok") {
          const page = await vm.fetch(app + "/");
          if (page.ok) return openPreview(vm, await page.text());
        }
      }
      await new Promise(resolve => setTimeout(resolve, 1000));
    }
    throw Error("App startup timed out. Check kubectl get pods and kubectl logs postgres.");
  } catch (error) {
    progress.textContent = error.message;
  }
}
