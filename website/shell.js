import {Terminal} from "./xterm.mjs";
import {FitAddon} from "./addon-fit.mjs";

const init = `
export PGUSER=postgres PGHOST=127.0.0.1 LD_LIBRARY_PATH=/opt/k8s
export HOME=/tmp PATH=/opt/k8s:/opt/k8s/pg/bin:$PATH KUBECONFIG=/tmp/config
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
export PS1="k8s-ir $ $(printf '\\033]133;A\\007')"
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
  // The guest emits OSC 133;A at each prompt, including after a slow rollout.
  const commands = [
    "kubectl create -f demo.json --validate=false",
    "kubectl get pods",
    "kubectl rollout status deploy/postgres --timeout=90s",
    "kubectl rollout status deploy/market --timeout=90s",
    "kubectl get pods",
  ];
  let finish;
  const done = new Promise(resolve => { finish = resolve; });
  let timer, typing = false, active = true;
  const stop = () => {
    if (!active) return;
    active = false;
    clearTimeout(timer);
    prompt.dispose();
    finish();
  };
  const prompt = term.parser.registerOscHandler(133, data => {
    if (data !== "A") return false;
    const command = commands.shift();
    if (!command) stop();
    else {
      let index = 0;
      const type = () => {
        typing = index < command.length;
        shell.write(typing ? command[index++] : "\r");
        if (typing) timer = setTimeout(type, 24);
      };
      timer = setTimeout(type, 350);
    }
    return true;
  });
  const input = term.onData(data => {
    // BusyBox asks xterm for the cursor position at each prompt.
    if (!active || /^\x1b\[\d+;\d+R$/.test(data)) return shell.write(data);
    stop();
    shell.write((typing ? "\x15" : "") + data);
    typing = false;
  });
  term.focus();
  shell.output.pipeTo(new WritableStream({
    write: data => new Promise(resolve => term.write(data, resolve)),
  })).finally(() => {
    stop();
    input.dispose();
    observer.disconnect();
    term.writeln("\r\nShell closed. Restart for a fresh cluster.");
  });
  await done;
}

const apps = [
  ["k8s-ir", "#f47736"], ["PostgreSQL", "#5289db"],
  ["Market", "#20ac83"],
];
const system = ["Linux & tools", "#9299a8", "Kernel, shell, kubectl and remaining guest activity"];
const shared = ["tmpfs & shared", "#a176d4", "Shared memory and tmpfs pages outside the app totals"];

function graph(id, unit, series) {
  const figure = document.getElementById(id);
  const label = figure.querySelector("output");
  const svg = figure.querySelector("svg");
  const legend = document.createElement("div");
  legend.className = "legend";
  figure.append(legend);
  svg.innerHTML = '<path d="M0 2H400M0 40H400M0 78H400" stroke="var(--line)" stroke-dasharray="4 4"/>';
  const bands = series.map(([name, color, description]) => {
    const path = document.createElementNS(svg.namespaceURI, "path");
    path.setAttribute("fill", color);
    svg.append(path);
    const item = document.createElement("span");
    item.style.setProperty("--color", color);
    item.textContent = name;
    if (description) item.title = description;
    const value = document.createElement("output");
    item.append(value);
    legend.append(item);
    return {path, value};
  });
  const points = [];
  const format = n => n.toFixed(1) + unit;
  return (parts, used, capacity) => {
    // Process and guest counters are sampled sequentially and can straddle a tick.
    const sum = parts.reduce((a, b) => a + b, 0);
    const values = parts.map(n => sum > used ? n * used / sum : n);
    if (values.length < bands.length) values.push(Math.max(0, used - sum));
    label.textContent = format(used);
    const now = performance.now();
    let height = 0;
    points.push({now, edges: values.map(n => height += n)});
    while (now - points[0].now > 60000) points.shift();
    const scale = capacity ?? Math.max(64, ...points.map(p => 1.15 * p.edges.at(-1)));
    const y = n => 78 - 76 * n / scale;
    const xs = points.map(p => Math.max(0, 398 - (now - p.now) / 150));
    bands.forEach(({path, value}, i) => {
      value.textContent = format(values[i]);
      const top = points.map((p, j) => [xs[j], y(p.edges[i])]);
      const bottom = points.map((p, j) => [xs[j], y(p.edges[i - 1] ?? 0)]);
      top.push([400, top.at(-1)[1]]);
      bottom.push([400, bottom.at(-1)[1]]);
      path.setAttribute("d", "M" + top.concat(bottom.reverse()).join("L") + "Z");
    });
  };
}

// Read task ticks and proportional resident memory without spawning ps per task.
// Strip pid and (comm) first, so fields 14, 15 and 22 become 12, 13 and 20.
const sample = `
  tick=0
  while true; do
    if [ $((tick % 3)) -eq 0 ]; then
      df -k /data /tmp | while read device blocks used free percent path; do
        case "$path" in
          /data) disk=$used ;;
          /tmp) echo volumes "$disk" "$used" ;;
        esac
      done
    fi
    tick=$((tick+1))
    for p in /proc/[0-9]*/stat; do
      read -r stat < "$p" || continue
      case "$stat" in
        *" (k8s-ir) "*) group=0 ;;
        *" (postgres) "*|*" (initdb) "*) group=1 ;;
        *" (market) "*) group=2 ;;
        *) continue ;;
      esac
      set -- \${stat##*) }
      while read key value rest; do
        case "$key" in
          Pss:) pss=$value ;;
          Pss_Shmem:)
            echo "$group $p-\${20} $((\${12}+\${13})) $pss $value"
            break ;;
        esac
      done < "\${p%/stat}/smaps_rollup"
    done
    read name user nice system idle wait irq softirq steal rest < /proc/stat
    while read key value unit; do
      case "$key" in
        MemTotal:) total=$value ;;
        MemAvailable:) available=$value ;;
        Shmem:) shmem=$value; break ;;
      esac
    done < /proc/meminfo
    echo guest $((user+nice+system+irq+softirq+steal)) $((idle+wait)) "$total" "$available" "$shmem"
    sleep 1
  done
`;

export async function monitor(vm) {
  const cpu = graph("cpu", "%", [...apps, system]);
  const memory = graph("ram", " MiB", [...apps, shared, system]);
  const volumes = graph("volumes", " MiB", [["Postgres PVC", "#5289db"], ["tmpfs", "#a176d4"]]);
  const sampler = await vm.spawn("/bin/sh", ["-c", sample], {pty: false});
  sampler.stderr.cancel();
  let buffer = "", previous;
  let tasks = new Map();
  for await (const chunk of sampler.stdout.pipeThrough(new TextDecoderStream())) {
    const rows = (buffer + chunk).split("\n");
    buffer = rows.pop();
    for (const row of rows) {
      const [tag, ...fields] = row.split(" ");
      if (tag === "volumes") {
        const [disk, tmp] = fields.map(n => Number(n) / 1024);
        volumes([disk, tmp], disk + tmp);
        continue;
      }
      if (tag !== "guest") {
        const [key, ticks, pss, mapped] = fields;
        tasks.set(key, {group: Number(tag), ticks: Number(ticks), pss: Number(pss), mapped: Number(mapped)});
        continue;
      }
      const [busy, idle, total, available, shmem] = fields.map(Number);
      let sharedKiB = shmem;
      const ticks = [0, 0, 0], mib = [0, 0, 0];
      for (const [key, task] of tasks) {
        const last = previous?.tasks.get(key);
        ticks[task.group] += task.ticks - (last?.ticks ?? 0);
        mib[task.group] += task.pss / 1024;
        // PSS already charges each app its share of mapped tmpfs and shared pages.
        sharedKiB -= task.mapped;
      }
      if (previous) {
        const used = busy - previous.busy;
        const elapsed = used + idle - previous.idle;
        if (elapsed > 0) cpu(ticks.map(n => 100 * n / elapsed), 100 * used / elapsed, 100);
      }
      memory([...mib, Math.max(0, sharedKiB) / 1024], (total - available) / 1024);
      previous = {busy, idle, tasks};
      tasks = new Map();
    }
  }
}
