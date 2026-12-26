const fs = require('node:fs');
const { execFileSync } = require('node:child_process');
const { STATE_unit, STATE_dir, STATE_restore } = process.env;

try {
  if (STATE_unit && /^k8s-ir-[a-zA-Z0-9]{6}\.service$/.test(STATE_unit)) {
    // A failed start may already have collected the transient service.
    try {
      execFileSync('sudo', ['-n', 'systemctl', 'stop', STATE_unit], { stdio: 'pipe' });
    } catch (error) {
      if (!error.stderr?.toString().includes('not loaded')) throw error;
    }
  }
  if (STATE_dir) fs.rmSync(STATE_dir, { recursive: true, force: true });
} finally {
  if (STATE_restore)
    execFileSync('sudo', ['sysctl', '-w', 'kernel.apparmor_restrict_unprivileged_userns=1']);
}
