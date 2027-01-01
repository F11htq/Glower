#!/usr/bin/env node
/* ==========================================================================
   Системный агент GlowerOS

   Даёт рабочему столу (glower-panel) знания о машине и то, что требует
   прав: вызовы по HTTP на /rpc, только с 127.0.0.1.
   Запуск:  node agent/server.mjs [--port 8123] [--root ~/GlowerOS] [--system]

   Границы: всё, что опасно (запуск программ, питание, установка на диск,
   пакеты, сети Wi-Fi), закрыто и открывается только явными ключами
   --allow-*; произвольных команд нет ни в каком режиме. Файлы агент читает
   и пишет только внутри корневой папки. Наружу сам ходит лишь за погодой.
   ========================================================================== */
import { createServer } from 'node:http';
import { readFile, writeFile, mkdir, rm, rename, readdir, stat } from 'node:fs/promises';
import { existsSync, realpathSync, lstatSync, writeFileSync, unlinkSync } from 'node:fs';
import { randomBytes, timingSafeEqual } from 'node:crypto';
import { join, resolve, relative, dirname, sep, isAbsolute } from 'node:path';
import { homedir } from 'node:os';
import dns from 'node:dns';
import net from 'node:net';
import { execFile } from 'node:child_process';

/* Сеть: сначала IPv4, и пробовать оба протокола наперегонки.

   Node 18 (он в Ubuntu 24.04) берёт адреса в том порядке, в каком их отдал
   DNS, — обычно IPv6 первым — и не переключается на IPv4, если IPv6 есть
   на бумаге, но провайдер его не возит. Браузер в такой сети работает (он
   пробует оба сразу), а fetch агента висит до срока, и погода писала «нужна
   сеть» при живом интернете. */
try { dns.setDefaultResultOrder('ipv4first'); } catch(e){}
try { net.setDefaultAutoSelectFamily && net.setDefaultAutoSelectFamily(true); } catch(e){}

/* JSON по адресу. fetch, а не вышло — curl: он сам выбирает IPv4/IPv6,
   уважает системные настройки прокси и стоит в образе всегда */
async function возьмиJSON(адрес, { срок = 7000, headers = {} } = {}){
  try {
    const о = await fetch(адрес, { signal:AbortSignal.timeout(срок), headers });
    if (!о.ok) throw new Error('сервер ответил ' + о.status);
    return await о.json();
  } catch(первая){
    const заголовки = Object.entries(headers).flatMap(([к, з]) => ['-H', `${к}: ${з}`]);
    const текст = await new Promise((готово, беда) => {
      execFile('curl', ['-fsSL', '--max-time', String(Math.ceil(срок / 1000) + 3), ...заголовки, адрес],
        { maxBuffer:4 << 20 }, (е, вывод, ошибка) => е
          ? беда(new Error(String(ошибка || '').trim().split('\n').pop() || первая.message))
          : готово(вывод));
    });
    return JSON.parse(текст);
  }
}


const arg = (name, def) => {
  const i = process.argv.indexOf('--' + name);
  return i > 0 && process.argv[i + 1] ? process.argv[i + 1] : def;
};
const PORT = +arg('port', 8123);
const ROOT = resolve(arg('root', join(homedir(), 'GlowerOS')));
const ALLOW_OPEN   = process.argv.includes('--allow-open');    // открывать файлы в системе
const ALLOW_POWER  = process.argv.includes('--allow-power');   // выключение и перезагрузка
const ALLOW_LAUNCH = process.argv.includes('--allow-launch');  // запуск программ машины
const ALLOW_INSTALL= process.argv.includes('--allow-install'); // установка системы на диск
const ALLOW_NET    = process.argv.includes('--allow-net');     // подключение к сетям Wi-Fi
const ALLOW_PKG    = process.argv.includes('--allow-packages'); // установка программ машины
const ALLOW_ADMIN  = process.argv.includes('--allow-admin'); // административные действия панели управления
const SYSTEM       = process.argv.includes('--system') || ALLOW_POWER || ALLOW_LAUNCH;

/* счётчик изменений: оболочка по нему понимает, что папку правили снаружи */
let rev = 0;
const bump = () => { rev++; };


/* Программы системы, переписанные на Rust: id страницы → имя программы */
const НАТИВНЫЕ = { notepad:'glower-notepad', calc:'glower-calc', files:'glower-files', settings:'glower-settings', store:'glower-store',
  taskmgr:'glower-taskmgr', photos:'glower-photos', snip:'glower-snip', music:'glower-music', paint:'glower-paint',
  calendar:'glower-calendar', clock:'glower-clock', todo:'glower-todo', props:'glower-props' };

/* Системная корзина. GLOWER_TRASH — для проверок: им незачем трогать
   настоящую корзину машины */
const ПОГОДА = new Map();

function корзина(){
  const корень = process.env.GLOWER_TRASH
    || join(process.env.XDG_DATA_HOME || join(homedir(), '.local/share'), 'Trash');
  return { files:join(корень, 'files'), info:join(корень, 'info') };
}

/* ---------- защита: наружу корня не выходим ---------- */
/* Мало сравнить текст пути: ссылка внутри корня может вести наружу. Поэтому
   берём настоящий путь (realpath) самого глубокого существующего звена и
   сверяем его с настоящим путём корня. Битая ссылка отклоняется: запись
   через неё создала бы файл там, куда ведёт ссылка.
   сама_ссылка: для удаления и переименования важен сам объект, а не то, на
   что он указывает, — проверяем папку, где он лежит. */
let КОРЕНЬ_НАСТОЯЩИЙ = null;
function настоящий_корень(){
  try { return (КОРЕНЬ_НАСТОЯЩИЙ = realpathSync(ROOT)); }
  catch(e){ return ROOT; }
}
function внутри(корень, путь){
  const r = relative(корень, путь);
  return r === '' || !(r.startsWith('..') || isAbsolute(r));
}
function safe(parts, { сама_ссылка = false } = {}){
  const p = resolve(ROOT, ...(Array.isArray(parts) ? parts : String(parts || '').split('/')).filter(Boolean));
  const rel = relative(ROOT, p);
  if (rel.startsWith('..') || (rel.includes('..' + sep))) throw new Error('путь вне рабочей папки');
  let x = сама_ссылка && p !== ROOT ? dirname(p) : p;
  for (;;){
    let st = null;
    try { st = lstatSync(x); } catch(e){ if (e.code !== 'ENOENT') throw e; }
    if (st){
      let r;
      try { r = realpathSync(x); }
      catch(e){ throw new Error(st.isSymbolicLink() ? 'битая ссылка в рабочей папке' : e.message); }
      if (!внутри(настоящий_корень(), r)) throw new Error('путь вне рабочей папки (ссылка ведёт наружу)');
      break;
    }
    const вверх = dirname(x);
    if (вверх === x) break;
    x = вверх;
  }
  return p;
}

/* ---------- слежение за рабочей папкой ---------- */
import { watch } from 'node:fs';
let watcher = null;
function startWatch(){
  try {
    watcher = watch(ROOT, { recursive:true }, () => bump());
    watcher.on('error', () => { watcher = null; startPoll(); });
  } catch(e){ startPoll(); }
}
function startPoll(){                   // если рекурсивное слежение недоступно
  let last = '';
  setInterval(async () => {
    let sig = '';
    try { sig = String((await stat(ROOT)).mtimeMs); } catch(e){}
    if (last && sig !== last) bump();
    last = sig;
  }, 3000);
}

/* ---------- системный слой: только если запрошен ключом --system ---------- */
let SYS = {};
if (SYSTEM){
  const m = await import('./system.mjs');
  SYS = {
    ...m.power(ALLOW_POWER), ...m.sound, ...m.backlight, ...m.net, ...m.procs,
    ...m.apps(ALLOW_LAUNCH), ...m.hardware, ...m.wifi(ALLOW_NET), ...m.shots(ALLOW_LAUNCH),
    ...m.wallpapers,
    ...m.keyboard,
    ...m.locale,
    ...m.tray(ALLOW_LAUNCH),
    ...(await import('./install.mjs')).install(ALLOW_INSTALL),
    ...(await import('./packages.mjs')).packages(ALLOW_PKG),
    ...(await import('./av.mjs')).protection(),
    ...(await import('./games.mjs')).games(),
    ...(await import('./mouse.mjs')).mouse(),
    ...(await import('./key.mjs')).key({ root:ROOT, allowLaunch:ALLOW_LAUNCH }),
    ...(await import('./safe.mjs')).safe({ allowLaunch:ALLOW_LAUNCH }),
    ...(await import('./relay.mjs')).relay({ root:ROOT, allowLaunch:ALLOW_LAUNCH, средаЭкрана:m.средаЭкрана }),
    ...(await import('./clock.mjs')).clock(),
    ...(await import('./antenna.mjs')).antenna(),
    ...(await import('./sleep.mjs')).sleep({ allowPower:ALLOW_POWER }),
    ...(await import('./store.mjs')).store(),
    ...(await import('./screens.mjs')).screens(),
    ...(await import('./admin.mjs')).admin(ALLOW_ADMIN),
    async 'sys.caps'(){ return m.capabilities({ power:ALLOW_POWER, launch:ALLOW_LAUNCH, open:ALLOW_OPEN, install:ALLOW_INSTALL, net:ALLOW_NET, packages:ALLOW_PKG }); }
  };
  /* Папку Windows готовим заранее — только в настоящем сеансе, где
     программы вообще разрешено запускать. */
  if (ALLOW_LAUNCH) m.подготовь_wine();
}

/* Не выключать посреди установки.

   Человек получил «dpkg was interrupted» — и дальше не мог ни обновить,
   ни поставить, ни удалить ничего. Так бывает, когда установку обрывают:
   выход из сеанса, перезагрузка, выключение, пока apt ещё работает.
   Установка — дочерний процесс сеанса, и вместе с сеансом погибает и она,
   оставляя пакеты наполовину распакованными.

   Проверяем здесь, в одном месте, через которое идут все просьбы о питании:
   из панели, со стола, с клавиатуры. Спящий режим пропускаем — после него
   работа просто продолжится. Наша же «Обновить и перезагрузить» зовёт
   питание только после того, как установка кончилась. */
if (SYS['sys.power'] && SYS['pkg.job']){
  const питание = SYS['sys.power'];
  SYS['sys.power'] = async (доводы = {}) => {
    if (['reboot', 'poweroff', 'logout'].includes(доводы.action)){
      const j = await SYS['pkg.job']().catch(() => null);
      if (j && j.running)
        throw new Error('Сейчас идёт установка программ' + (j.name ? ' («' + j.name + '»)' : '')
          + ' — если прервать её выключением или выходом, система останется наполовину '
          + 'обновлённой. Подождите, пока закончится: ход виден в Магазине и в «Параметрах».');
    }
    return питание(доводы);
  };
}

/* разговор поверхностей оболочки: рабочий стол и панель задач */
const BUS = (await import('./bus.mjs')).bus();

/* Экран входа: он живёт до всякого рабочего стола, и системный слой ему не
   нужен — нужен только разговор с greetd. Появляется, лишь когда агент
   запущен именно как экран входа. */
const LOGIN = process.env.GREETD_SOCK
  ? (await import('./login.mjs')).login()
  : {};

/* ---------- методы, доступные оболочке ---------- */
const API = {
  ...BUS,
  ...LOGIN,
  async ping(){
    return { ok:true, agent:'glower-agent', version:'1.2', root:ROOT,
             platform:process.platform, node:process.version, pid:process.pid,
             canOpen:ALLOW_OPEN, system:SYSTEM,
             canPower:ALLOW_POWER, canLaunch:ALLOW_LAUNCH, rev };
  },
  async 'fs.rev'(){ return { rev }; },
  async 'fs.read'({ path }){ return { body: await readFile(safe(path), 'utf8') }; },
  async 'fs.write'({ path, body }){
    const p = safe(path);
    await mkdir(dirname(p), { recursive:true });
    await writeFile(p, body ?? '', 'utf8');
    bump(); return { ok:true };
  },
  async 'fs.writeDataUrl'({ path, dataUrl }){
    const p = safe(path);
    await mkdir(dirname(p), { recursive:true });
    const b64 = String(dataUrl).split(',')[1] || '';
    await writeFile(p, Buffer.from(b64, 'base64'));
    bump(); return { ok:true };
  },
  async 'fs.mkdir'({ path }){ await mkdir(safe(path), { recursive:true }); bump(); return { ok:true }; },
  async 'fs.remove'({ path }){ await rm(safe(path, { сама_ссылка:true }), { recursive:true, force:true }); bump(); return { ok:true }; },
  /* Корзина — системная, по стандарту freedesktop: та же, что у
     Проводника и у любой программы Linux. Удалённое со стола не пропадает
     и не прячется в памяти страницы, а лежит в ~/.local/share/Trash,
     откуда его видно и можно вернуть. */
  async 'fs.trash'({ path }){
    const p = safe(path);
    const { files, info } = корзина();
    await mkdir(files, { recursive:true }); await mkdir(info, { recursive:true });
    const имя = p.split(sep).pop();
    let куда = имя, n = 1;
    while (existsSync(join(files, куда)) || existsSync(join(info, куда + '.trashinfo'))){
      n++;
      const т = имя.lastIndexOf('.');
      куда = т > 0 ? `${имя.slice(0, т)} (${n})${имя.slice(т)}` : `${имя} (${n})`;
    }
    const когда = new Date(Date.now() - new Date().getTimezoneOffset() * 60000).toISOString().slice(0, 19);
    await writeFile(join(info, куда + '.trashinfo'),
      `[Trash Info]\nPath=${encodeURI(p).replace(/%2F/gi, '/')}\nDeletionDate=${когда}\n`);
    try { await rename(p, join(files, куда)); }
    catch(e){
      /* Другой диск: переименованием не перенести — копируем и убираем */
      if (e.code !== 'EXDEV') { await rm(join(info, куда + '.trashinfo'), { force:true }); throw e; }
      const { cp } = await import('node:fs/promises');
      await cp(p, join(files, куда), { recursive:true });
      await rm(p, { recursive:true, force:true });
    }
    bump(); return { ok:true, 'имя':куда };
  },
  async 'fs.trash.count'(){
    try { return { 'сколько':(await readdir(корзина().files)).length }; } catch(e){ return { 'сколько':0 }; }
  },
  async 'fs.trash.empty'(){
    const { files, info } = корзина();
    for (const д of [files, info]){
      let список = [];
      try { список = await readdir(д); } catch(e){}
      for (const ф of список) await rm(join(д, ф), { recursive:true, force:true });
    }
    return { ok:true };
  },
  async 'fs.rename'({ from, to }){ await rename(safe(from, { сама_ссылка:true }), safe(to)); bump(); return { ok:true }; },
  async 'fs.stat'({ path }){
    const st = await stat(safe(path));
    return { size:st.size, dir:st.isDirectory(), ctime:+st.birthtimeMs || +st.ctimeMs, mtime:+st.mtimeMs };
  },
  async 'sys.open'({ path }){
    if (!ALLOW_OPEN) throw new Error('открытие в системе выключено: запустите агент с ключом --allow-open');
    const p = safe(path);
    const { spawn } = await import('node:child_process');
    const cmd = process.platform === 'darwin' ? 'open'
              : process.platform === 'win32' ? 'explorer' : 'xdg-open';
    spawn(cmd, [p], { detached:true, stdio:'ignore' }).unref();
    return { ok:true, opened:p, via:cmd };
  },
  /* Программы системы на Rust (glower-notepad, glower-calc): страница
     открывает их настоящими окнами, а не своими. Путь к файлу — внутри
     рабочей папки, как у всех вызовов страницы. Какие из них есть на
     машине, страница спрашивает один раз: нет — открывает свои. */
  /* Значок программы с Flathub — для нативного Магазина: у него самого
     нет HTTPS. Берём простой адрес, а нет там — спрашиваем Flathub, где
     лежит. Скачанное храним на диске: значок не меняется. */
  async 'store.icon'({ ид }){
    const id = String(ид || '');
    if (!/^[A-Za-z0-9._-]{3,120}$/.test(id)) return { 'есть':false };
    const папка = join(process.env.XDG_CACHE_HOME || join(homedir(), '.cache'), 'glower', 'магазин');
    const файл = join(папка, id + '.png');
    const отдай = б => ({ 'есть':true, 'данные':'data:image/png;base64,' + б.toString('base64') });
    try { return отдай(await readFile(файл)); } catch(e){}
    const возьми = async адрес => {
      try {
        const о = await fetch(адрес, { signal:AbortSignal.timeout(8000) });
        return о.ok ? Buffer.from(await о.arrayBuffer()) : null;
      } catch(e){ return null; }
    };
    let б = await возьми('https://dl.flathub.org/repo/appstream/x86_64/icons/128x128/' + id + '.png');
    if (!б){
      try {
        const о = await fetch('https://flathub.org/api/v2/appstream/' + encodeURIComponent(id),
          { signal:AbortSignal.timeout(8000) }).then(r => r.ok ? r.json() : null);
        const адрес = о && (о.icon || (Array.isArray(о.icons) && о.icons.length
          ? (о.icons.find(x => x.height === 128) || о.icons[0]).url : ''));
        if (адрес) б = await возьми(адрес);
      } catch(e){}
    }
    if (!б) return { 'есть':false };
    try { await mkdir(папка, { recursive:true }); await writeFile(файл, б); } catch(e){}
    return отдай(б);
  },
  /* Погода — для виджета стола и панели. Раньше её спрашивала страница
     сама; теперь страницы нет, и спрашивает агент: у него есть сеть.
     Ответ храним полчаса — погода так быстро не меняется. */
  async 'weather'({ город }){
    const где = String(город || 'Москва').trim().slice(0, 60);
    const было = ПОГОДА.get(где);
    if (было && Date.now() - было.ts < 30 * 60000) return было;
    const итог = await (await import('./weather.mjs')).погода(где, (адрес, о = {}) => возьмиJSON(адрес, о));
    ПОГОДА.set(где, итог);
    return итог;
  },
  async 'sys.native.list'(){
    if (!ALLOW_LAUNCH) return { list:[] };
    const каталоги = String(process.env.PATH || '').split(':').filter(Boolean);
    const есть = имя => каталоги.some(к => existsSync(join(к, имя)));
    return { list:Object.keys(НАТИВНЫЕ).filter(id => есть(НАТИВНЫЕ[id])) };
  },
  async 'sys.native'({ программа, путь, раздел, найти }){
    if (!ALLOW_LAUNCH) throw new Error('запуск программ выключен: запустите агент с ключом --allow-launch');
    const имя = НАТИВНЫЕ[программа];
    if (!имя) throw new Error('нет такой программы: ' + программа);
    /* Параметрам — раздел, который открыть: только латиница, иначе это
       уже не раздел, а что-то подсунутое */
    const доводы = путь ? [safe(путь)]
      : программа === 'files' && раздел === 'trash' ? ['--trash']
      : раздел && /^[a-z0-9]{1,20}$/.test(String(раздел)) ? [String(раздел)] : [];
    /* Магазину — что искать: те же знаки, что пропускает сам поиск */
    if (найти && /^[\w+.\- а-яё]{2,60}$/i.test(String(найти))) доводы.push('--find=' + String(найти));
    const { spawn } = await import('node:child_process');
    /* Агент поднимается раньше оконного сервера — окружение экрана берём
       у системного слоя, иначе окно не увидит экрана */
    const env = { ...(SYSTEM ? await (await import('./system.mjs')).средаЭкрана() : process.env), GLOWER_ROOT:ROOT };
    await new Promise((готово, беда) => {
      const п = spawn(имя, доводы, { detached:true, stdio:'ignore', env });
      п.once('error', беда);
      п.once('spawn', готово);
      п.unref();
    });
    return { ok:true, программа:имя };
  },
  ...SYS,
  /* Программа Windows из Проводника: путь у него свой, от корня файлов
     агента, а системному слою нужен настоящий. */
  async 'sys.windows.open'({ path }){
    if (!SYS['sys.windows.run']) throw new Error('системный слой выключен: запустите агент с ключом --system');
    return SYS['sys.windows.run']({ 'путь':safe(path) });
  },
  async 'sys.info'(){
    const { totalmem, freemem, cpus, hostname, userInfo, uptime, release } = await import('node:os');
    return { host:hostname(), user:userInfo().username, platform:process.platform, release:release(),
             cpus:cpus().length, mem:totalmem(), memFree:freemem(), uptime:Math.round(uptime()) };
  }
};

/* ---------- сервер: статика оболочки + JSON-RPC ---------- */
/* CORS больше не открываем: агента зовут панель и скрипты, а не сайты. */
const send = (res, code, body, headers = {}) => {
  res.writeHead(code, { 'Cache-Control':'no-store', ...headers });
  res.end(body);
};

/* Защита от запросов из браузера. Прослушивания одного 127.0.0.1 мало:
   любая открытая страница может слать запросы на localhost, а DNS rebinding
   подставляет чужое имя узла. Поэтому:
   - Host должен быть localhost / 127.0.0.1 / [::1] (без чужих имён);
   - Origin у наших клиентов (ureq, curl, node fetch) не бывает, а браузер
     ставит его на любой кросс-доменный POST, — есть Origin, значит отказ. */
const ХОСТЫ = new Set(['localhost', '127.0.0.1', '[::1]']);
function чужой_запрос(req){
  if (req.headers.origin) return 'запрос из браузера отклонён';
  const h = String(req.headers.host || '');
  const m = h.match(/^(\[[0-9a-f:]+\]|[^:]+)(?::(\d+))?$/i);
  if (!m || !ХОСТЫ.has(m[1].toLowerCase())) return 'неверный адрес узла';
  if (m[2] && +m[2] !== PORT) return 'неверный порт';
  return null;
}
/* ---------- токен агента ----------

   Привязки к 127.0.0.1 и проверки Origin мало: до порта дотянется любая
   программа на машине, в том числе чужого пользователя. Поэтому /rpc
   отвечает только тому, кто показал токен. Токен случайный, живёт столько,
   сколько живёт агент, и лежит файлом, который читает только его хозяин:

     <каталог>/glower-agent-<порт>.token   (права 0600), одна строка:
     X-Glower-Token: <64 шестнадцатеричных знака>

   Строка — готовый заголовок: shell-скрипты передают файл прямо в curl
   (curl -H @файл), панель и проверки читают его так же.
   Каталог: $GLOWER_TOKEN_DIR, иначе $XDG_RUNTIME_DIR, иначе /tmp.
   Не вышло записать токен — агент не стартует: открытый агент хуже мёртвого. */
const ТОКЕН = randomBytes(32).toString('hex');
const ТОКЕН_ФАЙЛ = join(process.env.GLOWER_TOKEN_DIR || process.env.XDG_RUNTIME_DIR || '/tmp',
  `glower-agent-${PORT}.token`);
function запиши_токен(){
  /* Прежний файл от прошлого запуска убираем; чужой (в /tmp такое возможно)
     не трогаем и по ссылке не идём — пусть лучше агент не встанет. */
  try {
    const st = lstatSync(ТОКЕН_ФАЙЛ);
    if (process.getuid && st.uid !== process.getuid()) throw new Error('файл токена принадлежит другому пользователю');
    unlinkSync(ТОКЕН_ФАЙЛ);
  } catch(e){ if (e.code !== 'ENOENT') throw e; }
  writeFileSync(ТОКЕН_ФАЙЛ, `X-Glower-Token: ${ТОКЕН}\n`, { flag:'wx', mode:0o600 });
}
try { запиши_токен(); }
catch(e){
  console.error(`Агент не запущен: не вышло записать токен в ${ТОКЕН_ФАЙЛ} — ${e.message}`);
  process.exit(1);
}
process.on('exit', () => { try { unlinkSync(ТОКЕН_ФАЙЛ); } catch(e){} });
for (const сигнал of ['SIGTERM', 'SIGINT', 'SIGHUP']) process.on(сигнал, () => process.exit(0));
const токен_верный = req => {
  const ждём = Buffer.from(ТОКЕН);
  const есть = Buffer.from(String(req.headers['x-glower-token'] || ''));
  return есть.length === ждём.length && timingSafeEqual(есть, ждём);
};

const МАКС_ТЕЛО = 32 * 1024 * 1024; // самый большой законный вызов — запись файла

const server = createServer(async (req, res) => {
  const отказ = чужой_запрос(req);
  if (отказ) return send(res, 403, отказ);
  if (req.method === 'OPTIONS') return send(res, 403, 'forbidden');

  if (req.url.split('?')[0] === '/rpc'){
    if (!токен_верный(req))
      return send(res, 401, JSON.stringify({ ok:false, error:'нужен токен агента' }),
        { 'Content-Type':'application/json; charset=utf-8' });
    let raw = '';
    let размер = 0;
    let много = false;
    req.on('data', c => {
      if (много) return;
      размер += c.length;
      if (размер > МАКС_ТЕЛО){
        много = true;
        send(res, 413, JSON.stringify({ ok:false, error:'запрос слишком большой' }),
          { 'Content-Type':'application/json; charset=utf-8', 'Connection':'close' });
        req.destroy();
        return;
      }
      raw += c;
    });
    req.on('end', async () => {
      if (много) return;
      let out;
      try {
        const { method, params } = JSON.parse(raw || '{}');
        if (!API[method]) throw new Error('нет такого метода: ' + method);
        out = { ok:true, result: await API[method](params || {}) };
      } catch(e){ out = { ok:false, error:String(e.message || e) }; }
      send(res, 200, JSON.stringify(out), { 'Content-Type':'application/json; charset=utf-8' });
    });
    return;
  }

  /* Кроме /rpc агент ничего не отдаёт: страницы рабочего стола больше
     нет, её файлы ему раздавать незачем. */
  send(res, 404, 'not found');
});

/* Папки человека — на его языке; где какая, пишем в user-dirs.dirs, чтобы
   их находили все программы (agent/folders.mjs). Файл — только в настоящем
   сеансе, когда корень лежит в домашней папке, а не в проверках.
   Встречающего файла на столе нет: первое, что видит человек на своём
   рабочем столе, не должно быть нашей запиской. */
{
  const п = await import('./folders.mjs');
  const дом = homedir();
  const свой = ROOT.startsWith(дом + '/');
  await п.подготовь_папки({ root:ROOT, писать:свой }).catch(e => console.error('папки:', e.message));
  if (свой) п.следи_за_языком(ROOT);
}

startWatch();

/* Сон сорвался — сказать человеку: иначе он видит только, что машина
   погасла и включилась, и думает, что сна в системе нет (agent/sleep.mjs) */
if (SYSTEM){
  const { события } = await import('./sleep.mjs');
  события.on('итог', р => {
    BUS['ui.say']({ 'тема':'сон', что:{ заголовок:р.заголовок, текст:р.текст, исход:р.исход } }).catch(() => {});
  });
}

/* ---------- пробуждение машины ----------

   О том, что машина спала, не знал никто. Со стороны это выглядело так:
   открыл крышку — и система будто не сразу вернулась. Часть беды была в
   связях шины: они остаются открытыми в мёртвый сокет, и браузер узнаёт об
   этом через минуты. Эту часть лечит срок ожидания на той стороне. Вторая
   часть — здесь: сказать вслух, что был сон, чтобы каждый освежил своё.

   Узнаём по разрыву во времени: таймер заведён на секунду, а прошло
   полминуты — значит, между двумя тиками машина спала. Способ грубый, но
   верный на любой машине и не требует ни logind, ни прав. */
{
  const ШАГ = 1000, ПОРОГ = 25000;
  let прежде = Date.now();
  setInterval(async () => {
    const теперь = Date.now();
    const разрыв = теперь - прежде - ШАГ;
    прежде = теперь;
    if (разрыв < ПОРОГ) return;
    const спали = Math.round(разрыв / 1000);
    console.log(`  машина просыпается: сна было около ${спали} с`);
    try { await BUS['ui.say']({ 'тема':'пробуждение', что:{ 'сколько':спали } }); } catch(e){}

    /* Запирать или нет — решает оболочка, а не мы: там лежат настройки
       человека и там же известно, задан ли у него пароль. Наше дело —
       сказать, что был сон. */
  }, ШАГ);
}

/* Слушаем только себя. Агент делает на машине почти всё — ставит программы,
   выключает питание, заводит людей, — и открывать его наружу нельзя ни на
   минуту. Раньше он слушал все сети сразу: в домашней сети до него мог
   дотянуться любой сосед по Wi-Fi, и защищал нас только брандмауэр. */
server.listen(PORT, '127.0.0.1', () => {
  console.log(`\n  Агент GlowerOS запущен`);
  console.log(`  Оболочка:      http://localhost:${PORT}`);
  console.log(`  Рабочая папка: ${ROOT}`);
  console.log(`  Разрешено: чтение и запись только внутри этой папки.`);
  console.log(`  Открытие файлов в системе: ${ALLOW_OPEN ? 'разрешено ключом --allow-open' : 'выключено'}`);
  console.log(`  Системный слой:            ${SYSTEM ? 'включён ключом --system' : 'выключен'}`);
  if (SYSTEM){
    console.log(`    громкость, яркость, сеть, процессы, список программ: чтение и настройка`);
    console.log(`    питание:  ${ALLOW_POWER ? 'разрешено ключом --allow-power' : 'выключено'}`);
    console.log(`    запуск программ: ${ALLOW_LAUNCH ? 'разрешён ключом --allow-launch' : 'выключен'}`);
    console.log(`    установка на диск: ${ALLOW_INSTALL ? 'разрешена ключом --allow-install' : 'выключена'}`);
    console.log(`    сети Wi-Fi:        ${ALLOW_NET ? 'разрешены ключом --allow-net' : 'выключены'}`);
    console.log(`    программы машины:  ${ALLOW_PKG ? 'разрешены ключом --allow-packages' : 'выключены'}`);
    console.log(`    администрирование: ${ALLOW_ADMIN ? 'разрешено ключом --allow-admin (системные действия)' : 'только просмотр; изменения выключены'}`);
  }
  console.log(`  Произвольные команды агенту недоступны в любом режиме.\n`);
});
