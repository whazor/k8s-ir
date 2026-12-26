const fs = require('node:fs');
const { execFileSync, spawn } = require('node:child_process');
const { join, resolve } = require('node:path');
const { setTimeout: sleep } = require('node:timers/promises');

const env = process.env;
const run = (cmd, ...args) => execFileSync(cmd, args, { stdio: 'inherit' });
const save = (name, value) => fs.appendFileSync(env.GITHUB_STATE, name + '=' + value + '\n');

function download(dir) {
  const version = fs.readFileSync(join(__dirname, '../../packaging/version'), 'utf8').trim();
  const stem = 'k8s-ir_' + version + '_amd64';
  const base = 'https://github.com/whazor/k8s-ir/releases/download/v' + version + '/';
  const sums = execFileSync('curl', ['-fsSL', '--retry', '3', base + 'SHA256SUMS'], { encoding: 'utf8' }).split('\n');
  // Fall back to the Debian installer on older releases or stripped-down runners.
  const prerequisites = ['/usr/bin/crun', '/usr/sbin/ip', '/usr/bin/python3',
    '/usr/lib/x86_64-linux-gnu/libjansson.so.4', '/usr/lib/x86_64-linux-gnu/libbpf.so.1',
    '/usr/lib/x86_64-linux-gnu/libssl.so.3'];
  const archive = stem + '.tar.gz';
  const bundled = prerequisites.every(path => fs.existsSync(path)) &&
    sums.some(line => line.endsWith('  ' + archive));
  const name = bundled ? archive : stem + '.deb';
  const pkg = join(dir, name);
  run('curl', '-fsSL', '--retry', '3', base + name, '-o', pkg);
  const hash = require('node:crypto').createHash('sha256').update(fs.readFileSync(pkg)).digest('hex');
  if (!sums.includes(hash + '  ' + name))
    throw Error('k8s-ir package checksum mismatch');
  return pkg;
}

function prepareDelegation(dir) {
  const manifest = join(__dirname, '../../dev/bpf-token/Cargo.toml');
  const target = join(dir, 'target');
  run('cargo', 'build', '--locked', '--jobs', '2', '--manifest-path', manifest, '--target-dir', target);

  // Noble's libbpf predates tokens. Keep the token-aware library private to the server.
  const pkg = join(dir, 'libbpf.deb');
  run('curl', '-fsSL', '--retry', '3', '-o', pkg,
      'https://deb.debian.org/debian/pool/main/libb/libbpf/libbpf1_1.5.0-3_amd64.deb');
  const hash = require('node:crypto').createHash('sha256').update(fs.readFileSync(pkg)).digest('hex');
  if (hash !== '04c96ead3024888d80d08c8d08cc8cf4589f4614627acc69519f87ffb5adc1c2')
    throw Error('libbpf package checksum mismatch');
  run('dpkg-deb', '-x', pkg, dir);
  return join(target, 'debug/bpf-token');
}

async function start() {
  if (process.platform !== 'linux' || process.arch !== 'x64')
    throw Error('Use an Ubuntu 24.04 amd64 runner');
  const dir = fs.mkdtempSync(join(env.RUNNER_TEMP, 'k8s-ir-'));
  save('dir', dir);
  const started = performance.now();
  const pkg = env.INPUT_PACKAGE || download(dir);
  let bin = '/usr/bin';
  const helper = prepareDelegation(dir);
  if (pkg.endsWith('.tar.gz')) {
    run('tar', '-xzf', resolve(pkg), '-C', dir);
    bin = join(dir, 'usr/bin');
  } else {
    run('sudo', 'apt-get', 'update', '-qq');
    run('sudo', 'apt-get', 'install', '-y', '--no-install-recommends', resolve(pkg));
  }

  // Ubuntu hosted runners restrict unprivileged user namespaces by default.
  const key = 'kernel.apparmor_restrict_unprivileged_userns';
  if (env.RUNNER_ENVIRONMENT === 'github-hosted' &&
      fs.existsSync('/proc/sys/kernel/apparmor_restrict_unprivileged_userns') &&
      execFileSync('sysctl', ['-n', key]).toString().trim() === '1') {
    save('restore', '1');
    run('sudo', 'sysctl', '-w', key + '=0');
  }
  const installed = performance.now();
  const images = join(dir, 'images');
  const image = env.INPUT_IMAGE;
  run(join(bin, 'k8s-ir-prepare'), images, ...(image ? ['--image', image] : []));
  const prepared = performance.now();
  const stdout = join(dir, 'url');
  const log = join(dir, 'server.log');
  const unit = dir.split('/').pop() + '.service';
  save('unit', unit);
  const server = spawn(join(__dirname, '../../dev/bpf-token/run'), [
    '/usr/bin/env', 'LD_LIBRARY_PATH=' + join(dir, 'usr/lib/x86_64-linux-gnu'), join(bin, 'k8s-ir'),
  ], {
    detached: true,
    stdio: ['ignore', fs.openSync(stdout, 'w'), fs.openSync(log, 'w')],
    env: { ...env, K8S_IR_UNIT: unit, K8S_IR_TOKEN_HELPER: helper,
           K8S_IR_NETWORK: 'ebpf', K8S_IR_IMAGES: images },
  });
  server.unref();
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
    console.log(`Package ${Math.round(installed - started)} ms, images ${Math.round(prepared - installed)} ms, startup ${Math.round(performance.now() - prepared)} ms`);
    console.log('k8s-ir listening on ' + url);
    return;
  }
  throw Error('k8s-ir failed to start. ' + fs.readFileSync(log, 'utf8'));
}

start().catch(error => { console.error(error.message); process.exitCode = 1; });
