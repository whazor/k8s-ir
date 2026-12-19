const fs = require('node:fs');
const { execFileSync, spawn } = require('node:child_process');
const { join, resolve } = require('node:path');
const { setTimeout: sleep } = require('node:timers/promises');

const env = process.env;
const run = (cmd, ...args) => execFileSync(cmd, args, { stdio: 'inherit' });
const save = (name, value) => fs.appendFileSync(env.GITHUB_STATE, name + '=' + value + '\n');

async function start() {
  if (process.platform !== 'linux' || process.arch !== 'x64')
    throw Error('Use an Ubuntu 24.04 amd64 runner');
  const dir = fs.mkdtempSync(join(env.RUNNER_TEMP, 'k8s-ir-'));
  save('dir', dir);
  let pkg = env.INPUT_PACKAGE;
  if (!pkg) {
    const version = fs.readFileSync(join(__dirname, '../../packaging/version'), 'utf8').trim();
    const name = 'k8s-ir_' + version + '_amd64.deb';
    const base = 'https://github.com/whazor/k8s-ir/releases/download/v' + version + '/';
    pkg = join(dir, name);
    for (const file of [name, 'SHA256SUMS'])
      run('curl', '-fsSL', '--retry', '3', base + file, '-o', join(dir, file));
    const hash = require('node:crypto').createHash('sha256').update(fs.readFileSync(pkg)).digest('hex');
    if (!fs.readFileSync(join(dir, 'SHA256SUMS'), 'utf8').split('\n').includes(hash + '  ' + name))
      throw Error('k8s-ir package checksum mismatch');
  }
  run('sudo', 'apt-get', 'update', '-qq');
  run('sudo', 'apt-get', 'install', '-y', '--no-install-recommends', resolve(pkg));

  // Ubuntu hosted runners restrict unprivileged user namespaces by default.
  const key = 'kernel.apparmor_restrict_unprivileged_userns';
  if (env.RUNNER_ENVIRONMENT === 'github-hosted' &&
      fs.existsSync('/proc/sys/kernel/apparmor_restrict_unprivileged_userns') &&
      execFileSync('sysctl', ['-n', key]).toString().trim() === '1') {
    save('restore', '1');
    run('sudo', 'sysctl', '-w', key + '=0');
  }
  const images = join(dir, 'images');
  const image = env.INPUT_IMAGE;
  run('k8s-ir-prepare', images, ...(image ? ['--image', image] : []));
  const stdout = join(dir, 'url');
  const log = join(dir, 'server.log');
  const server = spawn('k8s-ir', [], {
    detached: true,
    stdio: ['ignore', fs.openSync(stdout, 'w'), fs.openSync(log, 'w')],
    env: { ...env, K8S_IR_NETWORK: 'rootless', K8S_IR_IMAGES: images },
  });
  server.unref();
  save('pid', server.pid);
  for (let i = 0; i < 200; i++) {
    await sleep(50);
    if (server.exitCode !== null || server.signalCode) break;
    const url = fs.readFileSync(stdout, 'utf8').split('\n')[0];
    if (!/^http:\/\/127\.0\.0\.1:\d+$/.test(url)) continue;
    const kubeconfig = join(dir, 'kubeconfig');
    fs.writeFileSync(kubeconfig, JSON.stringify({
      apiVersion: 'v1', kind: 'Config', 'current-context': 'k8s-ir',
      clusters: [{ name: 'k8s-ir', cluster: { server: url } }],
      contexts: [{ name: 'k8s-ir', context: { cluster: 'k8s-ir' } }],
    }));
    fs.appendFileSync(env.GITHUB_ENV, 'KUBECONFIG=' + kubeconfig + '\n');
    for (const [key, value] of Object.entries({ url, kubeconfig, images }))
      fs.appendFileSync(env.GITHUB_OUTPUT, key + '=' + value + '\n');
    console.log('k8s-ir listening on ' + url);
    return;
  }
  throw Error('k8s-ir failed to start. ' + fs.readFileSync(log, 'utf8'));
}

start().catch(error => { console.error(error.message); process.exitCode = 1; });
