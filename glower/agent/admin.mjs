/* Расширенное управление системой GlowerOS.
 * Без shell: только execFile и фиксированный список команд.
 * Подключение к RPC выполняется отдельным шагом — см. docs/INTEGRATION.md.
 */
import { execFile as execFileCb } from 'node:child_process';
import { promisify } from 'node:util';
import { readdir, readFile, lstat } from 'node:fs/promises';
import { homedir } from 'node:os';
import { join } from 'node:path';

const execFile = promisify(execFileCb);
const ALLOWED = new Set([
  'systemctl', 'journalctl', 'lsblk', 'lspci', 'lsusb',
  'getent', 'id', 'groups', 'ufw'
]);
const UNIT = /^[A-Za-z0-9_.@:-]{1,180}\.service$/;
const USER = /^[a-z_][a-z0-9_-]{0,31}\$?$/i;
const GROUP = /^[a-z_][a-z0-9_-]{0,31}$/i;
const CRITICAL = new Set([
  'dbus.service', 'systemd-logind.service', 'systemd-udevd.service',
  'NetworkManager.service', 'systemd-resolved.service',
  'polkit.service', 'sshd.service', 'display-manager.service'
]);

function boundedInt(value, fallback, min, max) {
  const n = Number.parseInt(value, 10);
  return Number.isFinite(n) ? Math.max(min, Math.min(max, n)) : fallback;
}
function cleanText(value, max = 160) {
  return String(value ?? '').replace(/[\u0000-\u001f\u007f]/g, '').slice(0, max);
}
function parseLines(s) {
  return String(s).split(/\r?\n/).map(x => x.trim()).filter(Boolean);
}
export function parseLsblk(json) {
  const data = typeof json === 'string' ? JSON.parse(json) : json;
  const walk = (items, parent = null) => (items || []).flatMap(x => {
    const row = {
      name: cleanText(x.name, 128), path: cleanText(x.path, 256),
      type: cleanText(x.type, 32), size: cleanText(x.size, 32),
      filesystem: cleanText(x.fstype, 64), mountpoints: (x.mountpoints || []).filter(Boolean).map(v => cleanText(v, 256)),
      model: cleanText(x.model, 128), removable: x.rm === true || x.rm === 1,
      readOnly: x.ro === true || x.ro === 1, parent
    };
    return [row, ...walk(x.children, row.name)];
  });
  return walk(data.blockdevices);
}
export function parseServiceList(output) {
  return parseLines(output).map(line => {
    const [unit, load, active, sub, description = ''] = line.split('|');
    return { unit, load, active, sub, description: cleanText(description, 240),
      protected: CRITICAL.has(unit) };
  }).filter(x => UNIT.test(x.unit));
}
export function parseAutostartDesktop(content) {
  const fields = {};
  for (const line of String(content).split(/\r?\n/)) {
    const m = line.match(/^(Name|Exec|Hidden|X-GNOME-Autostart-enabled)=(.*)$/);
    if (m) fields[m[1]] = m[2].trim();
  }
  return {
    name: cleanText(fields.Name || '', 160),
    command: cleanText(fields.Exec || '', 240),
    enabled: fields.Hidden !== 'true' && fields['X-GNOME-Autostart-enabled'] !== 'false'
  };
}

export function admin(allowAdmin = false, injectedRun = null) {
  const run = injectedRun || (async (cmd, args = [], timeout = 8000) => {
    if (!ALLOWED.has(cmd)) throw new Error('Команда не входит в белый список');
    try {
      const { stdout } = await execFile(cmd, args, { timeout, maxBuffer: 2 * 1024 * 1024 });
      return stdout;
    } catch (e) {
      const reason = cleanText(e.stderr || e.message || 'Команда завершилась ошибкой', 500);
      throw new Error(reason.split('\n')[0]);
    }
  });
  const needAdmin = () => {
    if (!allowAdmin) throw new Error('Администрирование отключено: агент запущен без --allow-admin');
  };
  const unitName = value => {
    const unit = cleanText(value, 180);
    if (!UNIT.test(unit)) throw new Error('Некорректное имя службы');
    if (CRITICAL.has(unit)) throw new Error('Эта системная служба защищена от управления из панели');
    return unit;
  };

  return {
    async 'sys.admin.services'({ filter = '', state = 'all' } = {}) {
      const args = ['list-units', '--type=service', '--all', '--no-legend', '--plain',
        '--no-pager', '--full'];
      const raw = await run('systemctl', args);
      // Форматируем стабильный список отдельным запросом show; не парсим
      // локализованный табличный вывод systemctl.
      const names = parseLines(raw).map(line => line.split(/\s+/)[0]).filter(x => UNIT.test(x)).slice(0, 500);
      const q = cleanText(filter, 80).toLowerCase();
      const rows = [];
      for (const name of names) {
        const out = await run('systemctl', ['show', name, '--property=LoadState,ActiveState,SubState,Description', '--no-pager']);
        const props = Object.fromEntries(parseLines(out).map(x => {
          const i = x.indexOf('='); return i < 0 ? [x, ''] : [x.slice(0, i), x.slice(i + 1)];
        }));
        const row = { unit: name, load: props.LoadState || '', active: props.ActiveState || '',
          sub: props.SubState || '', description: cleanText(props.Description || '', 240),
          protected: CRITICAL.has(name) };
        if ((!q || `${name} ${row.description}`.toLowerCase().includes(q)) &&
            (state === 'all' || row.active === state)) rows.push(row);
      }
      return { total: rows.length, services: rows };
    },

    async 'sys.admin.service.action'({ unit, action } = {}) {
      needAdmin();
      const name = unitName(unit);
      const allowed = new Set(['start', 'stop', 'restart', 'enable', 'disable']);
      if (!allowed.has(action)) throw new Error('Недопустимое действие со службой');
      await run('systemctl', [action, name], 20000);
      return { ok: true, unit: name, action };
    },

    async 'sys.admin.autostart'() {
      const dirs = [
        join(homedir(), '.config/autostart'),
        '/etc/xdg/autostart'
      ];
      const entries = [];
      for (const dir of dirs) {
        for (const file of await readdir(dir).catch(() => [])) {
          if (!/^[A-Za-z0-9_.-]{1,180}\.desktop$/.test(file)) continue;
          const path = join(dir, file);
          try {
            const st = await lstat(path);
            if (!st.isFile() || st.isSymbolicLink()) continue;
            const parsed = parseAutostartDesktop(await readFile(path, 'utf8'));
            entries.push({ id: file, scope: dir.startsWith('/etc/') ? 'system' : 'user', ...parsed });
          } catch {}
        }
      }
      const userUnits = parseLines(await run('systemctl', ['--user', 'list-unit-files', '--type=service', '--no-legend', '--no-pager']).catch(() => ''))
        .map(line => {
          const [unit, enabled] = line.split(/\s+/);
          return UNIT.test(unit || '') ? { id: unit, name: unit, scope: 'user-systemd', enabled: enabled === 'enabled' } : null;
        }).filter(Boolean);
      return { desktop: entries, userServices: userUnits };
    },

    async 'sys.admin.autostart.action'({ unit, action } = {}) {
      needAdmin();
      const name = unitName(unit);
      if (!['enable', 'disable'].includes(action)) throw new Error('Разрешены только enable и disable');
      await run('systemctl', ['--user', action, name]);
      return { ok: true, unit: name, action };
    },

    async 'sys.admin.journal'({ query = '', unit = '', priority = 'all', since = '24 hours ago', limit = 200 } = {}) {
      const n = boundedInt(limit, 200, 1, 1000);
      const args = ['--no-pager', '--output=json', '-n', String(n)];
      const q = cleanText(query, 200);
      const u = cleanText(unit, 180);
      if (u) {
        if (!UNIT.test(u)) throw new Error('Некорректное имя службы');
        args.push('-u', u);
      }
      if (!['all','0','1','2','3','4','5','6','7'].includes(String(priority))) throw new Error('Некорректный уровень важности');
      if (priority !== 'all') args.push('-p', String(priority));
      const allowedSince = new Set(['1 hour ago','6 hours ago','24 hours ago','7 days ago','30 days ago','boot']);
      if (!allowedSince.has(since)) throw new Error('Недопустимый временной диапазон');
      args.push(since === 'boot' ? '-b' : '--since=' + since);
      const raw = await run('journalctl', args, 15000);
      const events = [];
      for (const line of parseLines(raw)) {
        try {
          const x = JSON.parse(line);
          const message = cleanText(x.MESSAGE || '', 1200);
          if (q && !message.toLowerCase().includes(q.toLowerCase())) continue;
          events.push({
            time: cleanText(x.__REALTIME_TIMESTAMP || '', 32),
            priority: cleanText(x.PRIORITY || '', 4),
            unit: cleanText(x._SYSTEMD_UNIT || x.SYSLOG_IDENTIFIER || '', 180),
            message
          });
        } catch {}
      }
      return { total: events.length, events };
    },

    async 'sys.admin.devices'() {
      const [pci, usb] = await Promise.all([
        run('lspci', ['-nnk']).catch(() => ''),
        run('lsusb', []).catch(() => '')
      ]);
      return { pci: parseLines(pci).slice(0, 500), usb: parseLines(usb).slice(0, 500) };
    },

    async 'sys.admin.drives'() {
      const raw = await run('lsblk', ['--json', '--bytes', '--output=NAME,PATH,TYPE,SIZE,FSTYPE,MOUNTPOINTS,MODEL,RM,RO']);
      return { devices: parseLsblk(raw) };
    },

    async 'sys.admin.users'() {
      const raw = await run('getent', ['passwd']);
      const users = parseLines(raw).map(line => {
        const p = line.split(':');
        if (p.length < 7) return null;
        return { name: cleanText(p[0], 32), uid: Number(p[2]), gid: Number(p[3]),
          home: cleanText(p[5], 256), shell: cleanText(p[6], 128), system: Number(p[2]) < 1000 };
      }).filter(Boolean).filter(x => x.uid < 60000);
      const groupsRaw = await run('getent', ['group']);
      const groups = parseLines(groupsRaw).map(line => {
        const p = line.split(':');
        return p.length >= 4 ? { name: cleanText(p[0], 32), gid: Number(p[2]),
          members: p[3].split(',').filter(Boolean).map(x => cleanText(x, 32)) } : null;
      }).filter(Boolean);
      return { users, groups };
    },

    async 'sys.admin.firewall'() {
      const status = await run('ufw', ['status', 'verbose']).catch(e => 'unavailable: ' + e.message);
      return { available: !String(status).startsWith('unavailable:'), status: cleanText(status, 5000) };
    },

    async 'sys.admin.firewall.action'({ action } = {}) {
      needAdmin();
      if (!['enable', 'disable', 'reload'].includes(action)) throw new Error('Недопустимое действие брандмауэра');
      await run('ufw', [action], 15000);
      return { ok: true, action };
    }
  };
}
