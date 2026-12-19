const fs = require('node:fs');
const { execFileSync } = require('node:child_process');
const { STATE_pid, STATE_dir, STATE_restore } = process.env;

try {
  if (STATE_pid && fs.existsSync('/proc/' + STATE_pid + '/exe') &&
      ['/usr/bin/k8s-ir', STATE_dir + '/usr/bin/k8s-ir'].includes(fs.readlinkSync('/proc/' + STATE_pid + '/exe'))) {
    process.kill(-Number(STATE_pid), 'SIGTERM');
  }
  if (STATE_dir) fs.rmSync(STATE_dir, { recursive: true, force: true });
} finally {
  if (STATE_restore)
    execFileSync('sudo', ['sysctl', '-w', 'kernel.apparmor_restrict_unprivileged_userns=1']);
}
