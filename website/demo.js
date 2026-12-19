import {deployDemo, watchPreview, prepareGuest} from "./preview.js";
import { startShell, monitor } from "./shell.js";
const state = document.querySelector("#state");
const startup = document.querySelector("#startup");
const output = document.querySelector("#output");
const request = document.querySelector("#request");
const run = document.querySelector("#run");
const program = document.querySelector("#program");
const maps = "/api/v1/namespaces/default/configmaps";
const requests = [
  ["GET", "/api/v1/nodes"],
  ["GET", "/api/v1/namespaces"],
  ["POST", maps, {apiVersion: "v1", kind: "ConfigMap", metadata: {name: "hello"}, data: {message: "Hello from k8s-ir!"}}],
  ["GET", maps + "/hello"],
  ["DELETE", maps + "/hello"],
  ["GET", "/version"],
];

let vm;
let running = false;
document.querySelector("#restart").onclick = () => location.reload();
window.addEventListener("pagehide", () => vm?.stop());
window.addEventListener("pageshow", event => { if (event.persisted) location.reload(); });

function status(message, ready = false) {
  state.textContent = message;
  state.classList.toggle("ready", ready);
  request.disabled = run.disabled = program.disabled = !ready;
}

async function send() {
  const [method, path, body] = requests[request.selectedIndex];
  const response = await vm.fetch("http://127.0.0.1:8080" + path, {
    method,
    headers: body ? {"Content-Type": "application/json"} : {},
    body: JSON.stringify(body),
  });
  const result = await response.text();
  output.textContent = method + " " + path + " → " + response.status + "\n\n";
  let formatted;
  try { formatted = JSON.stringify(JSON.parse(result), null, 2); } catch {}
  if (formatted) {
    const code = document.createElement("code");
    code.textContent = formatted;
    output.append(code);
    highlightCode(code, "json");
  } else {
    output.append(result);
  }
  output.scrollTop = 0;
  if (response.ok && body) request.selectedIndex++;
}

async function boot() {
  const {createKernel, serveWasiPrograms} = await import("./unkernel/web.mjs");
  const storage = document.querySelector("#storage");
  vm = await createKernel({
    memoryMiB: 640, worker: true,
    onProgress({stage, what, loaded, done}) {
      if (stage !== "download" || what !== "kernel") return;
      startup.value = 30 * loaded / startup.dataset.kernelBytes;
      if (done) status("Starting Linux…");
    },
    disks: [
      {kind: "data", template: "bundled", backend: "opfs", name: "k8s-ir-postgres"},
      {kind: "http", readOnly: true, url: new URL("./guest.squashfs", import.meta.url).href},
    ],
    onDiskError: () => { storage.textContent = "Volume error. Changes may not be saved."; },
  });
  if (vm.disks[0]?.backend !== "opfs") {
    storage.textContent = "Temporary volume. Close other demo tabs and restart to use browser storage.";
  }
  serveWasiPrograms(vm.vsock);
  startup.value = 35;
  status("Mounting tools…");
  const setup = await vm.exec("/bin/sh", ["-c", prepareGuest]);
  if (setup.exitCode !== 0) throw Error(setup.stderr || "Cannot mount guest filesystems");
  startup.value = 40;
  status("Starting k8s-ir…");
  const server = await vm.spawn("/bin/sh", ["-c", "K8S_IR_IMAGES=/tmp/images LD_LIBRARY_PATH=/opt/k8s exec /opt/k8s/k8s-ir 8080"], {pty: false});
  const errors = new Response(server.stderr).text();
  const stdout = server.stdout.getReader();
  const first = await stdout.read();
  if (first.done) throw Error(await errors || "Server exited before readiness");
  stdout.releaseLock();
  server.stdout.pipeTo(new WritableStream()).catch(() => {});
  server.ended.then(async () => {
    running = false;
    startup.hidden = true;
    status("Server stopped");
    output.textContent = await errors || "Restart to create a fresh cluster.";
  });
  running = true;
  startup.value = 55;
  status("Rolling out…");
  await deployDemo(vm);
  // The guest disk streams on demand. Track rollout milestones after Linux boots.
  const preview = watchPreview(vm, value => {
    startup.value = Math.max(startup.value, value);
  });
  monitor(vm).catch(error => console.warn("Guest metrics unavailable", error));
  await startShell(vm);
  await send();
  if (!running) return;
  status("Cluster ready", true);
  if (await preview) {
    startup.value = 100;
    setTimeout(() => { startup.hidden = true; }, 400);
  } else {
    startup.hidden = true;
  }
}

async function action(label, work) {
  status(label);
  try { await work(); }
  catch (error) { output.textContent = error.message; }
  finally { if (running) status("Cluster ready", true); }
}

document.querySelector("form").onsubmit = event => {
  event.preventDefault();
  action("Sending request…", send);
};

program.onchange = () => {
  const file = program.files[0];
  if (!file) return;
  program.value = "";
  action("Running WASI…", async () => {
    const input = new Uint8Array(await file.arrayBuffer());
    if (!WebAssembly.validate(input)) throw Error("Choose a valid WebAssembly module.");
    const result = await vm.exec("/bin/sh", ["-c",
      "cd /tmp && rm -f program.wasm && cat > program.wasm && chmod +x program.wasm && exec ./program.wasm"
    ], {input, signal: AbortSignal.timeout(15000), maxBuffer: 1024 * 1024});
    output.parentElement.open = true;
    output.textContent = (result.stdout + result.stderr) + "\nExit: " + (result.exitCode ?? result.signal);
  });
};

boot().catch(error => {
  startup.hidden = true;
  vm?.stop();
  status("Startup failed");
  document.querySelector("#terminal").textContent = error.message;
  output.textContent = error.message;
});
