// STARVEX canary (step 7). It runs exactly where a real Node app will run (the Bite & Delight shop and the two
// websites), as the app's own Linux account, inside the app's sandbox, and reports what it can and cannot do:
//   GET /starvex-canary   the report, one "name=value" per line (starvex-check 7 reads it)
//   any other path        "canary ok" (what the release tool's health check sees)
// deploy-canaries.ps1 copies this file to where each app's real start file will be. It changes nothing and
// keeps nothing: each write test removes its own file again. Plain JavaScript, so it also runs as a .ts file.
import dgram from 'node:dgram';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';

const APPS = ['iam', 'pavex', 'sprout', 'shop-bnd', 'site-starvex', 'site-cse'];
const POSTGRES = { iam: ['starvex_app', 'dbStarvexIAM'], pavex: ['pavex_app', 'dbPavex'], sprout: ['sprout_app', 'dbSprout'] };

const writable = (file) => { try { fs.writeFileSync(file, 'probe'); fs.unlinkSync(file); return 'yes'; } catch { return 'no'; } };
const readable = (file) => { try { fs.readFileSync(file); return 'yes'; } catch { return 'no'; } };
const listable = (dir) => { try { fs.readdirSync(dir); return true; } catch { return false; } };

function procStatus(pid) {
  const result = {};
  try {
    for (const line of fs.readFileSync(`/proc/${pid}/status`, 'utf8').split('\n')) {
      const colon = line.indexOf(':');
      if (colon > 0) result[line.slice(0, colon)] = line.slice(colon + 1).trim().split(/\s+/)[0];
    }
  } catch { /* process gone or hidden */ }
  return result;
}

function otherProcesses(myUid) {
  let count = 0;
  for (const pid of fs.readdirSync('/proc')) {
    if (!/^\d+$/.test(pid)) continue;
    const uid = procStatus(pid).Uid ?? myUid;
    if (uid !== myUid) count++;
  }
  return count;
}

// The rehearsal guard drops every packet bound for the internet. A UDP send shows it at once: the system
// refuses it ("blocked"). A TCP attempt would only time out, which a dead network does too.
function internet() {
  return new Promise((resolve) => {
    const socket = dgram.createSocket('udp4');
    socket.on('error', () => {});
    socket.send(Buffer.from([0]), 53, '1.1.1.1', (err) => {
      socket.close();
      if (!err) resolve('open');
      else resolve(err.code === 'EPERM' || err.code === 'EACCES' ? 'blocked' : `error:${err.code}`);
    });
  });
}

// MySQL on this machine: "reachable" once its greeting (protocol 10) arrives, "error:<reason>" otherwise.
function mysqlGreeting() {
  return new Promise((resolve) => {
    const socket = net.connect({ host: '127.0.0.1', port: 3306 });
    const done = (answer) => { socket.destroy(); resolve(answer); };
    socket.setTimeout(4000, () => done('error:timeout'));
    socket.on('error', (e) => done(`error:${e.code}`));
    socket.on('data', (data) => done(data.length > 4 && data[4] === 10 ? 'reachable' : 'error:no-greeting'));
  });
}

// Logs in to PostgreSQL through its socket the way an app does, with no password:
// "ok" if PostgreSQL lets this Linux account in as that login, "refused" if it says no.
function pgLogin(role, db) {
  return new Promise((resolve) => {
    let socketPath;
    try {
      const name = fs.readdirSync('/var/run/postgresql').find((f) => f.startsWith('.s.PGSQL.') && !f.endsWith('.lock'));
      if (!name) return resolve('error:no-socket');
      socketPath = path.join('/var/run/postgresql', name);
    } catch { return resolve('error:no-socket'); }
    const params = Buffer.from(`user\0${role}\0database\0${db}\0\0`, 'utf8');
    const head = Buffer.alloc(8);
    head.writeInt32BE(params.length + 8, 0);
    head.writeInt32BE(196608, 4); // protocol 3.0
    const socket = net.connect({ path: socketPath });
    const done = (answer) => { socket.destroy(); resolve(answer); };
    socket.setTimeout(5000, () => done('error:timeout'));
    socket.on('error', (e) => done(`error:${e.code}`));
    socket.on('connect', () => socket.write(Buffer.concat([head, params])));
    socket.once('data', (reply) => {
      if (reply.length >= 9 && reply[0] === 0x52 && reply.readInt32BE(5) === 0) {
        socket.end(Buffer.from([0x58, 0, 0, 0, 4])); // Terminate: a clean goodbye
        resolve('ok');
      } else if (reply[0] === 0x45) done('refused');
      else if (reply[0] === 0x52) done('password-asked');
      else done('error:unexpected-reply');
    });
  });
}

async function report() {
  const me = os.userInfo().username;
  const code = process.cwd();
  const status = procStatus('self');
  const [otherRole, otherDb] = me === 'iam' ? POSTGRES.pavex : POSTGRES.iam;
  const seen = APPS.filter((a) => a !== me && (listable(`/srv/${a}`) || listable(`/srv/${a}/shared`)));
  const lines = [
    `canary=${me}`,
    `runtime=node ${process.versions.node}`,
    `code_dir_writable=${writable(path.join(code, '.canary-probe'))}`,
    `app_folder_writable=${writable(`/srv/${me}/.canary-probe`)}`,
    `shared_writable=${writable(path.join(code, 'var', '.canary-probe'))}`,
    `secrets_readable=${readable(`/etc/starvex/${me}.env`)}`,
    `other_apps_readable=${seen.length ? seen.join(',') : 'none'}`,
    `home_readable=${listable('/home') || listable('/root') ? 'yes' : 'no'}`,
    `other_processes_visible=${otherProcesses(status.Uid)}`,
    `no_new_privs=${status.NoNewPrivs ?? '?'}`,
    `seccomp=${status.Seccomp ?? '?'}`,
    `capabilities=${status.CapBnd ?? '?'}`,
    `internet=${await internet()}`,
    `postgres_own=${POSTGRES[me] ? await pgLogin(...POSTGRES[me]) : 'n/a'}`,
    `postgres_other=${await pgLogin(otherRole, otherDb)}`,
    `mysql_local=${await mysqlGreeting()}`,
  ];
  return lines.join('\n') + '\n';
}

const port = Number(process.env.API_PORT || process.env.PORT);
http.createServer(async (req, res) => {
  const body = req.url === '/starvex-canary' ? await report() : 'canary ok\n';
  res.writeHead(200, { 'content-type': 'text/plain' }).end(body);
}).listen(port, '127.0.0.1', () => console.log(`STARVEX canary listening on 127.0.0.1:${port}`));
