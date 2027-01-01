import test from 'node:test';
import assert from 'node:assert/strict';
import { parseLsblk, parseServiceList, parseAutostartDesktop, admin } from '../agent/admin.mjs';

test('parseLsblk сохраняет иерархию дисков и разделов', () => {
  const rows = parseLsblk({ blockdevices: [{ name:'sda', path:'/dev/sda', type:'disk', size:1000,
    children:[{ name:'sda1', path:'/dev/sda1', type:'part', size:500, mountpoints:['/'] }] }] });
  assert.equal(rows.length, 2);
  assert.equal(rows[1].parent, 'sda');
  assert.deepEqual(rows[1].mountpoints, ['/']);
});

test('parseServiceList помечает критические службы', () => {
  const rows = parseServiceList('dbus.service|loaded|active|running|D-Bus\ncups.service|loaded|inactive|dead|CUPS');
  assert.equal(rows.length, 2);
  assert.equal(rows[0].protected, true);
  assert.equal(rows[1].protected, false);
});

test('parseAutostartDesktop понимает Hidden и отображаемое имя', () => {
  const item = parseAutostartDesktop('[Desktop Entry]\nName=Updater\nExec=updater\nHidden=true');
  assert.equal(item.name, 'Updater');
  assert.equal(item.enabled, false);
});

test('изменение службы закрыто без административного разрешения', async () => {
  const api = admin(false, async () => '');
  await assert.rejects(api['sys.admin.service.action']({unit:'cups.service', action:'stop'}), /--allow-admin/);
});

test('критические службы нельзя остановить даже с разрешением', async () => {
  const api = admin(true, async () => '');
  await assert.rejects(api['sys.admin.service.action']({unit:'dbus.service', action:'stop'}), /защищена/);
});

test('имя службы проверяется до вызова systemctl', async () => {
  let called = false;
  const api = admin(true, async () => { called = true; return ''; });
  await assert.rejects(api['sys.admin.service.action']({unit:'cups.service;reboot', action:'stop'}));
  assert.equal(called, false);
});
