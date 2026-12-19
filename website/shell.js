import {Terminal} from "./xterm.mjs";
import {FitAddon} from "./addon-fit.mjs";

const init = `
export PGUSER=postgres PGHOST=127.0.0.1 LD_LIBRARY_PATH=/tmp
export HOME=/tmp PATH=/tmp:/tmp/pg/bin:$PATH KUBECONFIG=/tmp/config
cd "$HOME"
cat > "$KUBECONFIG" <<'CONFIG'
apiVersion: v1
kind: Config
clusters:
- name: local
  cluster:
    server: http://127.0.0.1:8080
contexts:
- name: local
  context:
    cluster: local
    user: guest
current-context: local
users:
- name: guest
  user: {}
CONFIG
export PS1='k8s-ir $ '
exec /bin/sh -i
`;

export async function startShell(vm) {
  const box = document.querySelector("#terminal");
  const term = new Terminal({
    fontSize: innerWidth < 600 ? 13 : 15, lineHeight: 1.25, cursorBlink: true,
    theme: {background: "#161719", foreground: "#f6f6f5", cursor: "#ff8b4e"},
  });
  const fit = new FitAddon();
  term.loadAddon(fit);
  term.open(box);
  fit.fit();
  const shell = await vm.spawn("/bin/sh", ["-c", init], {cols: term.cols, rows: term.rows});
  const observer = new ResizeObserver(() => fit.fit());
  observer.observe(box);
  term.onResize(({cols, rows}) => shell.resize(cols, rows));
  const input = term.onData(data => shell.write(data));
  term.focus();
  shell.output.pipeTo(new WritableStream({
    write: data => new Promise(resolve => term.write(data, resolve)),
  })).finally(() => {
    input.dispose();
    observer.disconnect();
    term.writeln("\r\nShell closed. Restart for a fresh cluster.");
  });
  await shell.write("kubectl get pods\r");
}

function graph(id) {
  const figure = document.getElementById(id);
  const label = figure.querySelector("output");
  const svg = figure.querySelector("svg");
  svg.innerHTML = `
    <defs><linearGradient id="${id}-fill" x2="0" y2="1">
      <stop stop-color="currentColor" stop-opacity=".35"/>
      <stop offset="1" stop-color="currentColor" stop-opacity=".04"/>
    </linearGradient></defs>
    <path d="M0 2H400M0 40H400M0 78H400" stroke="var(--line)" stroke-dasharray="4 4"/>
    <path fill="url(#${id}-fill)"/>
    <path stroke="currentColor" stroke-width="2" fill="none" vector-effect="non-scaling-stroke"/>
    <circle cx="397" cy="78" r="3" fill="currentColor"/>`;
  const [, area, line] = svg.querySelectorAll("path");
  const points = [];
  return (value, text) => {
    const now = performance.now();
    const y = 78 - 76 * Math.max(0, Math.min(1, value));
    points.push({now, y});
    while (now - points[0].now > 60000) points.shift();
    const coords = points.map(p => [397 - (now - p.now) * 397 / 60000, p.y]);
    const d = "M" + coords.join("L");
    area.setAttribute("d", d + "V78H" + coords[0][0] + "Z");
    line.setAttribute("d", d);
    svg.querySelector("circle").setAttribute("cy", y);
    label.textContent = text;
  };
}

export async function monitor(vm) {
  const cpu = graph("cpu");
  const memory = graph("ram");
  const sampler = await vm.spawn("/bin/sh", ["-c", `
    while true; do
      read name user nice system idle wait irq softirq steal rest < /proc/stat
      while read key value unit; do
        case "$key" in
          MemTotal:) total=$value ;;
          MemAvailable:) available=$value; break ;;
        esac
      done < /proc/meminfo
      echo $((user+nice+system+irq+softirq+steal)) $((idle+wait)) "$total" "$available"
      sleep 1
    done
  `], {pty: false});
  sampler.stderr.cancel();
  let buffer = "", previous;
  for await (const chunk of sampler.stdout.pipeThrough(new TextDecoderStream())) {
    const rows = (buffer + chunk).split("\n");
    buffer = rows.pop();
    for (const row of rows) {
      const [busy, idle, total, available] = row.split(" ").map(Number);
      if (previous) {
        const used = busy - previous.busy;
        const elapsed = used + idle - previous.idle;
        if (elapsed > 0) cpu(used / elapsed, (100 * used / elapsed).toFixed(1) + "%");
      }
      previous = {busy, idle};
      memory(1 - available / total, ((total - available) / 1024).toFixed(1) + " MiB");
    }
  }
}
