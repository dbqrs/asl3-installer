#!/usr/bin/env bash
# ASL3 dashboard and interface customizations for Debian 13
# Allmon3 interface version 1.8; checked against allmon3 1.11-1.deb13.
#
# PACKAGES / COMPONENTS (already installed; this script customizes them)
#   asl3-appliance                 Main dashboard and reference / cheat-sheet pages.
#   cockpit-ws, cockpit-system     Cockpit login and Linux administration shell.
#   asl-web-ui                     ASL Web UI login and node administration pages.
#   allmon3                        Allmon3 branding, voter page and Favorite Launcher.
#   Runtime packages: apache2, python3, systemd, bash, coreutils, dpkg.
#
# INSTALL OPTIONS (default: dashboard and all installed application themes)
#   --skip-cockpit                 Skip Cockpit changes.
#   --skip-webui                   Skip ASL Web UI changes.
#   --skip-allmon                  Skip Allmon3 branding and Favorite Launcher changes.
#   --dashboard-only               Apply only the dashboard and reference pages.
#   --allmon-only                  Apply only Allmon3 branding and Favorite Launcher.
#   --no-restart                   Defer service restarts and the Apache reload.
#   WEB_DIRECTORY                 Optional dashboard web root, in place of the default.
#
# RESTORE OPTIONS (BACKUP is optional; omit it to use the saved originals)
#   --restore-all [BACKUP]         Revert every backed-up component, including dashboard.
#   --restore-dashboard [BACKUP]   Restore dashboard and reference files.
#   --restore-cockpit [BACKUP]     Restore Cockpit branding and entry pages.
#   --restore-webui [BACKUP]       Restore ASL Web UI branding.
#   --restore-allmon [BACKUP]      Restore stock Allmon3 branding only (keeps launcher).
#   --restore-allmon-ui [BACKUP]   Restore the launcher files and prior service state.
#   --remove-allmon-ui             Disable the launcher; open Original Allmon3.
#   --list-backups                List original backups and pre-change snapshots.
#   --backup-dir DIRECTORY        Use a different absolute backup root for this run.
#   --help, -h                    Show this reference without changing anything.
#
# COMMAND EXAMPLE (restore all saved originals; no backup path needed)
#   sudo bash asl3-dashboard-all-in-one.sh --restore-all
#
# BACKUP / RESTORE BEHAVIOR
#   Default backup root: /var/backups/asl3-dashboard/
#   original/COMPONENT/            Earliest known originals; kept across reruns.
#   runs/TIMESTAMP/                Complete snapshots of selected files before changes.
#   Reuse the same --backup-dir when listing or restoring from a custom backup root.
#   Each snapshot includes file hashes, permissions, ownership and symlink targets.
#   The script completes the selected files' backup before any installation writes.
#   Restore validates all selected originals first and saves a safety snapshot.
#   BACKUP can be original, latest, a listed run name or a full backup directory.
#   latest means the most recent matching pre-install snapshot; it may already be themed.
#   An explicit backup restores only the components that backup contains.
#   Original restore imports earlier per-component backups and adjacent .bak files.
#   Keep earlier backups: missing originals cannot be reconstructed as factory defaults.
#   A restore reverts installer-managed files, not the whole operating system.
#   Recorded package-version mismatches stop the restore to protect upgraded frontends.
#   Use one restore/remove option per run, without skip/only options or a web root.
#   --restore-allmon keeps the launcher; --restore-all also reverts the launcher.
#   Favorites, user/password files, Asterisk settings and fallback-ap.html are retained.
#
# EARLIER SCRIPT BACKUPS (accepted by the matching component restore option)
#   Cockpit:          /var/backups/asl3-cockpit-theme/
#   ASL Web UI:       /var/backups/asl3-webui-theme/
#   Allmon3 theme:    /var/backups/asl3-allmon3-theme/
#   Allmon3 launcher: /var/backups/asl3-allmon3-ui/
#   Dashboard: adjacent FILE.bak-TIMESTAMP copies (automatically imported).
#
# DEFAULTS / NOTES
#   Dashboard web root: /usr/share/asl3-appliance/web; public assets: /asl3/.
#   Shared favorites: /var/lib/asl3-allmon3-ui/favorites.json (preserved on reruns/restores).
#   Original Allmon3: /allmon3/index.html; voter page: /allmon3/voter.html.
#   Set LOGO_URL to a raw HTTPS PNG URL to override the default logo download.
#   Run from SSH: active Cockpit/Allmon3 services may restart; Cockpit may disconnect.
#   Asterisk is not restarted. Package updates may require rerunning this script.

set -euo pipefail

if [[ "${ASL3_BACKUP_CHILD:-}" != "1" ]]; then
    python3 - "$0" "$@" <<'ASL3_BACKUP_MANAGER_PY'
#!/usr/bin/python3
"""Up-front file snapshots and validated, transactional restore for the ASL3 installer.
Copyright 2026. SPDX-License-Identifier: AGPL-3.0-or-later.
"""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import shlex
import stat
import subprocess
import sys
import tempfile
from datetime import datetime, timezone

GROUPS = ('dashboard', 'cockpit', 'webui', 'allmon', 'allmon-ui')
DEFAULT_WEB = '/usr/share/asl3-appliance/web'
DEFAULT_BACKUPS = '/var/backups/asl3-dashboard'
UI = '/usr/local/share/asl3-allmon3-ui'
UI_NAMES = ('index.html', 'app.css', 'app.js', 'SOURCE.txt', 'LICENSE.txt', 'logo.png',
            'sources/favorites_server.py', 'sources/installer.py')
LEGACY = {'cockpit': '/var/backups/asl3-cockpit-theme', 'webui': '/var/backups/asl3-webui-theme',
          'allmon': '/var/backups/asl3-allmon3-theme', 'allmon-ui': '/var/backups/asl3-allmon3-ui'}
THEME_MARKERS = (b'ASL3 dashboard branding', b'ASL3 Favorite Launcher', b'ASL3 shared login',
                 b'asl3-default-theme.js', b'dashboard-theme.css', b'asl3-allmon3-ui')
PACKAGES = {'dashboard': ('asl3-appliance',), 'cockpit': ('cockpit-ws', 'cockpit-system'),
            'webui': ('asl-web-ui',), 'allmon': ('allmon3',), 'allmon-ui': ('allmon3',)}


class Manager:
    def __init__(self, script, argv):
        self.script = script
        self.argv = []
        self.staging = os.environ.get('DESTDIR', '')
        if self.staging and (not Path(self.staging).is_absolute() or Path(self.staging).resolve() == Path('/')):
            raise RuntimeError('DESTDIR must be an absolute staging directory other than /.')
        self.web = DEFAULT_WEB
        self.base_name = DEFAULT_BACKUPS
        self.action = None
        self.selector = 'original'
        self.no_restart = '--no-restart' in argv
        self.listing = False
        i = 0
        while i < len(argv):
            arg = argv[i]
            if arg == '--backup-dir':
                i += 1
                if i == len(argv) or argv[i].startswith('--'):
                    raise RuntimeError('--backup-dir requires an absolute directory.')
                self.base_name = self.logical(argv[i])
            elif arg == '--list-backups':
                self.listing = True
            elif arg.startswith('--restore-'):
                group = arg.removeprefix('--restore-')
                if group not in (*GROUPS, 'all'):
                    raise RuntimeError('Unknown option: ' + arg)
                if self.action:
                    raise RuntimeError('Use only one restore option per run.')
                self.action = group
                if i + 1 < len(argv) and not argv[i+1].startswith('-'):
                    i += 1
                    self.selector = argv[i]
            else:
                self.argv.append(arg)
                if not arg.startswith('-'):
                    if self.web != DEFAULT_WEB or self.argv.count(arg) > 1:
                        raise RuntimeError('Specify only one dashboard web directory.')
                    self.web = self.logical(arg)
                elif arg not in ('--allmon-only', '--dashboard-only', '--skip-cockpit', '--skip-webui',
                                  '--skip-allmon', '--no-restart', '--remove-allmon-ui', '--help', '-h'):
                    raise RuntimeError('Unknown option: ' + arg)
            i += 1
        if self.action and any(a != '--no-restart' for a in self.argv):
            raise RuntimeError('Use a restore option without install/skip/remove options or a web directory.')
        if '--allmon-only' in self.argv and any(a in self.argv for a in ('--skip-allmon', '--dashboard-only')):
            raise RuntimeError('--allmon-only cannot be combined with --skip-allmon or --dashboard-only.')
        if '--allmon-only' in self.argv and self.web != DEFAULT_WEB:
            raise RuntimeError('--allmon-only cannot be combined with a dashboard web directory.')
        if '--remove-allmon-ui' in self.argv and any(a not in ('--remove-allmon-ui', '--no-restart') for a in self.argv):
            raise RuntimeError('Use --remove-allmon-ui without install/skip options or a web directory.')
        if self.listing and (self.action or self.argv):
            raise RuntimeError('Use --list-backups on its own, optionally with --backup-dir.')
        self.base = self.path(self.base_name)

    def logical(self, value):
        if self.staging and (value == self.staging or value.startswith(self.staging.rstrip('/') + '/')):
            value = '/' + str(Path(value).relative_to(self.staging))
        p = Path(value)
        if not p.is_absolute() or '..' in p.parts or str(p) == '/':
            raise RuntimeError('Expected an absolute directory other than /: ' + value)
        return str(p)

    def path(self, name):
        if not Path(name).is_absolute() or '..' in Path(name).parts:
            raise RuntimeError('Invalid managed path: ' + name)
        return Path(self.staging + name)

    def safe(self, name):
        target = self.path(name)
        for parent in target.parents:
            if parent.is_symlink():
                raise RuntimeError('Refusing symlinked parent directory: ' + str(parent))
            if str(parent) == (self.staging or '/'):
                break
        return target

    def versions(self, groups):
        packages = {p for g in groups for p in PACKAGES[g]}
        result = {}
        for package in sorted(packages):
            r = subprocess.run(['dpkg-query', '-W', '-f=${Version}', package], text=True, capture_output=True)
            if r.returncode == 0:
                result[package] = r.stdout.strip()
        return result

    def paths(self, web=None):
        web = web or self.web
        self.logical(web)
        dashboard = [web + '/' + name for name in ('index.html', 'css/cover.css', 'js/index.js',
                     'cs.html', 'reference/index.html', 'img/dashboard-logo.png')]
        cockpit = []
        locations = ['/etc/cockpit/branding', '/usr/share/cockpit/branding/debian']
        osrelease = self.path('/etc/os-release')
        if osrelease.is_file():
            variant = re.search(r'(?m)^VARIANT_ID=[\'"]?([a-zA-Z0-9_.-]+)', osrelease.read_text())
            if variant:
                locations.append('/usr/share/cockpit/branding/debian-' + variant[1])
        for location in locations:
            cockpit += [location + '/' + n for n in ('branding.css', 'asl-dashboard-logo.png', 'favicon.ico', 'apple-touch-icon.png')]
        for folder, names in [('static', ('login.html',)), ('shell', ('index.html', 'shell.html'))]:
            root = '/usr/share/cockpit/' + folder
            cockpit += [root + '/' + n + suffix for n in names for suffix in ('', '.gz')]
            cockpit.append(root + '/asl3-default-theme.js')
        webroot = '/usr/share/asl-web-ui/www'
        webui = [webroot + '/' + n for n in ('index.html', 'dashboard-theme.css', 'dashboard-theme.js')]
        js = self.path(webroot + '/app.js')
        if js.is_file():
            webui += [webroot + '/' + n for n in sorted(set(re.findall(r'assets/logo-[A-Za-z0-9_-]+\.png', js.read_text())))]
        allmon = ['/etc/allmon3/custom.css', '/etc/allmon3/web.ini']
        allmon += ['/usr/share/allmon3/' + n for n in ('img/dashboard-logo.png', 'img/asl-sidebar-logo.png', 'index.html', 'voter.html')]
        ui = [UI + '/' + n for n in UI_NAMES] + ['/usr/local/lib/asl3-allmon3-ui/favorites_server.py',
              '/etc/apache2/conf-available/00-asl3-allmon3-ui.conf', '/etc/apache2/conf-enabled/00-asl3-allmon3-ui.conf',
              '/etc/asl3-allmon3-ui.json', '/etc/systemd/system/asl3-allmon3-ui.service']
        return dict(zip(GROUPS, (dashboard, cockpit, webui, allmon, ui)))

    def services(self):
        if self.staging:
            return {'active': False, 'enabled': False, 'cockpit_active': False, 'allmon_active': False}
        def check(action, service='asl3-allmon3-ui.service'):
            return subprocess.run(['systemctl', action, '--quiet', service],
                                  capture_output=True).returncode == 0
        return {'active': check('is-active'), 'enabled': check('is-enabled'),
                'cockpit_active': check('is-active', 'cockpit.service'),
                'allmon_active': check('is-active', 'allmon3.service')}

    def capture(self, file):
        info = {'kind': 'absent'}
        if file.is_symlink():
            st = file.lstat()
            info = {'kind': 'symlink', 'target': os.readlink(file)}
        elif file.exists():
            st = file.stat()
            if not stat.S_ISREG(st.st_mode):
                raise RuntimeError('Expected a regular file: ' + str(file))
            data = file.read_bytes()
            info = {'kind': 'file', 'sha256': hashlib.sha256(data).hexdigest(), '_data': data}
        else:
            return info
        info.update(mode=stat.S_IMODE(st.st_mode), uid=st.st_uid, gid=st.st_gid)
        return info

    def write_snapshot(self, parent, label, entries, groups, services=None, origins=None, web=None, versions=None):
        parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        tmp = Path(tempfile.mkdtemp(prefix='.pending-', dir=parent))
        try:
            manifest = {'format': 'asl3-dashboard-backup-v1', 'created': datetime.now(timezone.utc).isoformat(),
                        'web_root': web or self.web, 'groups': groups, 'files': {},
                        'services': services if services is not None else self.services(),
                        'package_versions': versions if versions is not None else self.versions(groups),
                        'origins': origins or {}}
            for name, entry in entries.items():
                item = {k:v for k,v in entry.items() if k != '_data'}
                manifest['files'][name] = item
                if item['kind'] == 'file':
                    f = tmp / 'files' / name.lstrip('/')
                    f.parent.mkdir(parents=True, exist_ok=True)
                    f.write_bytes(entry['_data'])
                    if hashlib.sha256(f.read_bytes()).hexdigest() != item['sha256']:
                        raise RuntimeError('Backup verification failed: ' + name)
            favorites = self.path('/var/lib/asl3-allmon3-ui/favorites.json')
            if favorites.is_file() and not favorites.is_symlink():
                shutil.copy2(favorites, tmp / 'favorites.json.saved')
            (tmp / 'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
            final = parent / label
            if final.exists():
                raise RuntimeError('Backup already exists: ' + str(final))
            os.rename(tmp, final)
            return final
        except BaseException:
            shutil.rmtree(tmp, ignore_errors=True)
            raise

    def snapshot(self, groups, purpose='before-install', paths=None):
        mapping = paths or self.paths()
        entries = {name:self.capture(self.safe(name)) for group in groups for name in mapping[group]}
        stamp = datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%S.%fZ') + '-' + str(os.getpid()) + '-' + purpose
        result = self.write_snapshot(self.base / 'runs', stamp, entries,
                                     {g:mapping[g] for g in groups})
        print('Complete pre-change backup:', result, flush=True)
        return result

    def load(self, directory):
        if directory.is_symlink() or not directory.is_dir():
            raise RuntimeError('Backup directory is missing or is a symlink: ' + str(directory))
        manifest_file = directory / 'manifest.json'
        if manifest_file.is_symlink():
            raise RuntimeError('Backup manifest is a symlink.')
        m = json.loads(manifest_file.read_text())
        if m.get('format') != 'asl3-dashboard-backup-v1':
            raise RuntimeError('Not a unified installer backup: ' + str(directory))
        allowed = self.paths(m['web_root'])
        if not set(m['groups']).issubset(GROUPS) or set(m['files']) != {p for paths in m['groups'].values() for p in paths}:
            raise RuntimeError('Invalid backup group or file inventory.')
        entries = {}
        for g, paths in m['groups'].items():
            for name in paths:
                # Web UI hashed assets may have changed after a package upgrade.
                asset = g == 'webui' and re.fullmatch(r'/usr/share/asl-web-ui/www/assets/logo-[A-Za-z0-9_-]+\.png', name)
                if name not in allowed[g] and not asset:
                    raise RuntimeError('Unexpected restore target: ' + name)
                self.safe(name)
                item = m['files'][name].copy()
                if item['kind'] == 'file':
                    source = directory / 'files' / name.lstrip('/')
                    for p in [source, *list(source.parents)[:len(Path(name).parts)-1]]:
                        if p.is_symlink():
                            raise RuntimeError('Backup file/parent is a symlink: ' + str(p))
                    data = source.read_bytes()
                    if hashlib.sha256(data).hexdigest() != item['sha256']:
                        raise RuntimeError('Missing or changed backup file: ' + name)
                    item['_data'] = data
                elif item['kind'] == 'symlink':
                    if not isinstance(item.get('target'), str) or '\x00' in item['target']:
                        raise RuntimeError('Invalid backup symlink: ' + name)
                elif item['kind'] != 'absent':
                    raise RuntimeError('Invalid backup file type: ' + name)
                entries[name] = item
        return m, entries

    def legacy(self, group, names):
        result, origins = {}, {}
        service_state = None
        if group == 'dashboard':
            copies = {name:sorted(self.safe(name).parent.glob(Path(name).name + '.bak-*')) for name in names}
            copies = {n:[p for p in items if re.fullmatch(r'.*\.bak-[0-9]{8}-[0-9]{6}-[0-9]+',p.name)] for n,items in copies.items()}
            stamps = [p.name.split('.bak-',1)[1] for items in copies.values() for p in items]
            if stamps:
                first_stamp = min(stamps)
                # Older dashboard installers only copied files that already existed.
                # A file absent from that first backup set was created by the installer.
                for name, items in copies.items():
                    first = next((p for p in items if p.name.endswith('.bak-'+first_stamp)), None)
                    result[name] = self.capture(first) if first else {'kind':'absent'}
                    origins[name] = str(first) if first else 'Absent in first legacy dashboard backup set '+first_stamp
            return result, origins, service_state
        root = self.path(LEGACY[group])
        if root.is_symlink():
            raise RuntimeError('Legacy backup root is a symlink: ' + str(root))
        for backup in sorted(root.glob('*')):
            if not backup.is_dir() or backup.name.startswith('.'):
                continue
            if backup.is_symlink() or (backup / 'manifest.json').is_symlink():
                raise RuntimeError('Legacy backup is a symlink: ' + str(backup))
            m = json.loads((backup / 'manifest.json').read_text())
            records = {}
            if group == 'cockpit':
                for n, present in m['files'].items():
                    records[m['target']+'/'+n] = (present, backup/'originals'/n)
                for n, present in m.get('extra_files', {}).items():
                    records[n] = (present, backup/'extra_originals'/n.lstrip('/'))
            elif group == 'webui':
                records = {m['target']+'/'+n:(present, backup/'originals'/n) for n,present in m['files'].items()}
            elif group == 'allmon':
                records = {n:(present, backup/'originals'/n.lstrip('/')) for n,present in m['files'].items()}
            else:
                if m.get('format') != 1:
                    raise RuntimeError('Unrecognized legacy interface backup: ' + str(backup))
                if service_state is None:
                    service_state = {'active': m['service_active'], 'enabled': m['service_enabled']}
                for n, item in m['files'].items():
                    if n not in names or n in result:
                        continue
                    if item['kind'] == 'file':
                        original = self.capture(backup/'files'/n.lstrip('/'))
                        if original['kind'] != 'file' or original['sha256'] != item['sha256']:
                            raise RuntimeError('Legacy backup checksum failed: ' + n)
                        original['mode'] = item['mode']
                    else:
                        original = item.copy()
                    result[n] = original;origins[n] = str(backup)
            for n, (present, source) in records.items():
                if n not in names or n in result:
                    continue
                if present and not (source.exists() or source.is_symlink()):
                    raise RuntimeError('Missing legacy original: ' + str(source))
                result[n] = self.capture(source) if present else {'kind': 'absent'}
                origins[n] = str(backup)
        return result, origins, service_state

    def ensure_originals(self, current, groups):
        m, all_entries = self.load(current)
        for group in groups:
            baseline = self.base / 'original' / group
            names = m['groups'][group]
            if baseline.exists():
                bm, be = self.load(baseline)
                if bm['web_root'] != self.web and group == 'dashboard':
                    raise RuntimeError('Dashboard web root changed. Use a separate --backup-dir for that web root.')
                missing = set(names) - set(be)
                if not missing:
                    continue
                # New package assets get their own originals without replacing earlier originals.
                newnames = sorted(missing)
            else:
                bm, be = None, {}
                newnames = names
            entries = {n:all_entries[n] for n in newnames}
            imported, origins, services = self.legacy(group, newnames)
            entries.update(imported)
            for n, item in entries.items():
                data = item.get('_data', b'')
                if n not in imported and any(marker in data for marker in THEME_MARKERS):
                    raise RuntimeError('Original backup is missing for an already-customized file: ' + n +
                                       '. Keep existing backups; no installation changes were made.')
            entries.update(be)
            combined_names = sorted(entries)
            if bm:
                origins = {**origins, **bm.get('origins', {})}
                services = bm['services']
            pending_name = group + '-updated-' + str(os.getpid()) if bm else group
            pending = self.write_snapshot(self.base/'original', pending_name, entries,
                                          {group:combined_names}, services=services or m['services'],
                                          origins=origins, versions=bm['package_versions'] if bm else m['package_versions'])
            if bm:
                # Retain the previous baseline manifest as an archive when its inventory grows.
                os.rename(baseline, baseline.with_name(group+'-archive-'+datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%S.%fZ')))
                os.rename(pending, baseline)
            if imported:
                print('Originals recovered from earlier installer backups:', group, len(imported), 'files', flush=True)

    def install_groups(self):
        if '--remove-allmon-ui' in self.argv:
            return ['allmon-ui']
        if '--allmon-only' in self.argv:
            return ['allmon', 'allmon-ui']
        result = ['dashboard']
        if '--dashboard-only' not in self.argv:
            for group, flag, directory in [('cockpit','--skip-cockpit','/usr/share/cockpit'),
                         ('webui','--skip-webui','/usr/share/asl-web-ui'), ('allmon','--skip-allmon','/usr/share/allmon3')]:
                if flag not in self.argv and self.path(directory).is_dir():
                    result.append(group)
                    if group == 'allmon':
                        result.append('allmon-ui')
        return result

    def child(self, args):
        env = dict(os.environ, ASL3_BACKUP_CHILD='1')
        return subprocess.run(['bash', self.script, *args], env=env).returncode

    def activate(self, groups, services):
        if self.staging:
            return
        if self.no_restart:
            print('Activation deferred (--no-restart). Reload Apache and restart affected services separately.', flush=True)
            return
        def run(args, check=True):
            return subprocess.run(args, check=check, capture_output=True, text=True)
        if 'allmon-ui' in groups:
            run(['systemctl','daemon-reload'])
            run(['systemctl','enable' if services['enabled'] else 'disable','asl3-allmon3-ui.service'], False)
            run(['systemctl','restart' if services['active'] else 'stop','asl3-allmon3-ui.service'], services['active'])
        if 'allmon' in groups and services.get('allmon_active'):
            run(['systemctl','restart','allmon3.service'])
        if 'cockpit' in groups and services.get('cockpit_active'):
            run(['systemctl','restart','cockpit.service'])
        if 'allmon-ui' in groups:
            run(['apache2ctl','configtest'])
            run(['systemctl','reload','apache2.service'])

    def apply(self, entries):
        # Validate all destinations before touching any of them.
        for name in entries:
            dest = self.safe(name)
            if dest.exists() and dest.is_dir() and not dest.is_symlink():
                raise RuntimeError('Restore destination is a directory: ' + name)
        for name, item in entries.items():
            dest = self.safe(name)
            if item['kind'] == 'absent':
                if dest.exists() or dest.is_symlink():
                    dest.unlink()
                continue
            dest.parent.mkdir(parents=True, exist_ok=True)
            fd, temp = tempfile.mkstemp(prefix='.asl3-restore-', dir=dest.parent)
            temp = Path(temp)
            try:
                if item['kind'] == 'file':
                    with os.fdopen(fd, 'wb') as f:
                        f.write(item['_data']);f.flush();os.fsync(f.fileno())
                    os.chmod(temp, item['mode'])
                else:
                    os.close(fd);temp.unlink();temp.symlink_to(item['target'])
                if os.geteuid() == 0:
                    os.chown(temp, item.get('uid',0), item.get('gid',0), follow_symlinks=False)
                os.replace(temp, dest)
            finally:
                if temp.exists() or temp.is_symlink():
                    temp.unlink()

    def check_versions(self, versions, groups):
        current = self.versions(groups)
        for package in {p for g in groups for p in PACKAGES[g]}:
            if package in versions and package in current and versions[package] != current[package]:
                raise RuntimeError('Package version changed since backup: '+package+'. Refusing to restore older package frontend files.')

    def restore(self):
        groups = list(GROUPS) if self.action == 'all' else [self.action]
        files, mapping, services, versions = {}, {}, None, {}
        if self.selector == 'original':
            for group in groups:
                directory = self.base/'original'/group
                if not directory.exists():
                    # Permit restoring an older installation without rerunning the theme first.
                    names = self.paths()[group]
                    imported, _, _ = self.legacy(group, names)
                    if not imported:
                        customized = [n for n in names if any(marker in self.capture(self.safe(n)).get('_data', b'') for marker in THEME_MARKERS)]
                        if customized:
                            raise RuntimeError('Original backups are missing for customized '+group+' files. Nothing was restored; keep/recover the earlier backups.')
                        if self.action == 'all':
                            print('No installer backup for', group, '- left unchanged.', flush=True)
                            continue
                        raise RuntimeError('No original backup found for ' + group)
                    snapshot = self.snapshot([group], 'legacy-import')
                    self.ensure_originals(snapshot, [group])
                m, entries = self.load(directory)
                self.check_versions(m['package_versions'], [group])
                files.update(entries);mapping.update(m['groups']);versions.update(m['package_versions'])
                if group == 'allmon-ui':
                    services = m['services']
                print('Restore source:', directory, flush=True)
        else:
            if self.selector == 'latest':
                candidates = sorted((self.base/'runs').glob('*/manifest.json'))
                candidates = [p.parent for p in candidates if '-before-install' in p.parent.name]
                candidates = [p for p in candidates if self.action == 'all' or self.action in self.load(p)[0]['groups']]
                if not candidates:
                    raise RuntimeError('No matching pre-install backup found.')
                directory = candidates[-1]
            else:
                directory = Path(self.selector).absolute()
                if not directory.is_dir():
                    # Also accept the timestamped backup name without a full path.
                    directory = self.base/'runs'/self.selector
            manifest_path = directory/'manifest.json'
            raw = json.loads(manifest_path.read_text())
            if raw.get('format') != 'asl3-dashboard-backup-v1':
                if self.action in ('all', 'dashboard'):
                    raise RuntimeError('Use a unified backup for --restore-all/--restore-dashboard.')
                # Maintain compatibility with exact directories printed by older script versions.
                self.snapshot(groups, 'before-legacy-restore')
                return self.child(['--restore-'+self.action, str(directory), *(['--no-restart'] if self.no_restart else [])])
            m, entries = self.load(directory)
            groups = list(m['groups']) if self.action == 'all' else groups
            if not set(groups).issubset(m['groups']):
                raise RuntimeError('Selected backup does not contain the requested component.')
            mapping = {g:m['groups'][g] for g in groups}
            files = {n:entries[n] for names in mapping.values() for n in names}
            services, versions = m['services'], m['package_versions']
            print('Restore source:', directory, flush=True)
        groups = list(mapping)
        if not files:
            raise RuntimeError('No original installer backups were found. Nothing was changed.')
        self.check_versions(versions, groups)
        # All backup bytes and targets have been checked before creating this safety snapshot.
        safety = self.snapshot(groups, 'before-restore', mapping)
        _, rollback = self.load(safety)
        old_services = self.services()
        desired_services = dict(old_services)
        if services:
            desired_services.update({k:services[k] for k in ('active','enabled')})
        try:
            self.apply(files)
            self.activate(groups, desired_services)
        except BaseException:
            self.apply(rollback)
            self.activate(groups, old_services)
            raise
        print('Restored:', ', '.join(groups), flush=True)
        print('Favorites and authentication files were preserved. Asterisk was not restarted.', flush=True)
        return 0

    def run(self):
        if any(arg in ('--help','-h') for arg in self.argv):
            return self.child(self.argv)
        if not self.staging and os.geteuid() != 0:
            raise RuntimeError('Run this script with sudo from SSH.')
        self.safe(self.base_name)
        if self.base.is_symlink():
            raise RuntimeError('Backup root must not be a symlink.')
        self.base.mkdir(mode=0o700, parents=True, exist_ok=True)
        if self.base.stat().st_mode & 0o022:
            raise RuntimeError('Backup root must not be writable by group/others: ' + str(self.base))
        with (self.base/'.lock').open('a') as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise RuntimeError('Another installation or restore is using this backup directory.')
            if self.listing:
                for m in sorted(self.base.glob('original/*/manifest.json')) + sorted(self.base.glob('runs/*/manifest.json')):
                    if '-archive-' not in str(m):
                        data = json.loads(m.read_text())
                        print(m.parent, '['+', '.join(data['groups'])+']', flush=True)
                return 0
            if self.action:
                return self.restore()
            groups = self.install_groups()
            snapshot = self.snapshot(groups)
            # Disabling a launcher does not establish a new original baseline.
            if '--remove-allmon-ui' not in self.argv:
                self.ensure_originals(snapshot, groups)
            result = self.child(self.argv)
            status = {'status':'complete' if result == 0 else 'failed', 'exit_code':result}
            (snapshot/'result.json').write_text(json.dumps(status)+'\n')
            if result:
                print('Installation failed; the complete pre-change backup is retained:', snapshot, file=sys.stderr)
            else:
                restore_command = 'sudo bash asl3-dashboard-all-in-one.sh --restore-all'
                if self.base_name != DEFAULT_BACKUPS:
                    restore_command += ' --backup-dir ' + shlex.quote(self.base_name)
                print('Restore original appearance:', restore_command, flush=True)
            return result


def main():
    try:
        return Manager(sys.argv[1], sys.argv[2:]).run()
    except Exception as error:
        print('Backup/restore error:', error, file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())

ASL3_BACKUP_MANAGER_PY
    exit $?
fi


WEB_ROOT="${DESTDIR:-}/usr/share/asl3-appliance/web"
# Change this raw GitHub URL if you move the logo; LOGO_URL may also be supplied in the environment.
LOGO_URL="${LOGO_URL:-https://raw.githubusercontent.com/dbqrs/asl3/main/logo200.png}"
CUSTOM_WEB_ROOT=false
SKIP_COCKPIT=false
SKIP_WEBUI=false
SKIP_ALLMON=false
RESTORE_ALLMON=""
RESTORE_ALLMON_UI=""
REMOVE_ALLMON_UI=false
ALLMON_ONLY=false
RESTORE_WEBUI=""
RESTORE_COCKPIT=""
COCKPIT_ARGS=()

usage() {
    cat <<'ASL3_USAGE'
ASL3 dashboard and interface customizations for Debian 13
Allmon3 interface version 1.8; checked against allmon3 1.11-1.deb13.

PACKAGES / COMPONENTS (already installed; this script customizes them)
  asl3-appliance                 Main dashboard and reference / cheat-sheet pages.
  cockpit-ws, cockpit-system     Cockpit login and Linux administration shell.
  asl-web-ui                     ASL Web UI login and node administration pages.
  allmon3                        Allmon3 branding, voter page and Favorite Launcher.
  Runtime packages: apache2, python3, systemd, bash, coreutils, dpkg.

INSTALL OPTIONS (default: dashboard and all installed application themes)
  --skip-cockpit                 Skip Cockpit changes.
  --skip-webui                   Skip ASL Web UI changes.
  --skip-allmon                  Skip Allmon3 branding and Favorite Launcher changes.
  --dashboard-only               Apply only the dashboard and reference pages.
  --allmon-only                  Apply only Allmon3 branding and Favorite Launcher.
  --no-restart                   Defer service restarts and the Apache reload.
  WEB_DIRECTORY                 Optional dashboard web root, in place of the default.

RESTORE OPTIONS (BACKUP is optional; omit it to use the saved originals)
  --restore-all [BACKUP]         Revert every backed-up component, including dashboard.
  --restore-dashboard [BACKUP]   Restore dashboard and reference files.
  --restore-cockpit [BACKUP]     Restore Cockpit branding and entry pages.
  --restore-webui [BACKUP]       Restore ASL Web UI branding.
  --restore-allmon [BACKUP]      Restore stock Allmon3 branding only (keeps launcher).
  --restore-allmon-ui [BACKUP]   Restore the launcher files and prior service state.
  --remove-allmon-ui             Disable the launcher; open Original Allmon3.
  --list-backups                List original backups and pre-change snapshots.
  --backup-dir DIRECTORY        Use a different absolute backup root for this run.
  --help, -h                    Show this reference without changing anything.

COMMAND EXAMPLE (restore all saved originals; no backup path needed)
  sudo bash asl3-dashboard-all-in-one.sh --restore-all

BACKUP / RESTORE BEHAVIOR
  Default backup root: /var/backups/asl3-dashboard/
  original/COMPONENT/            Earliest known originals; kept across reruns.
  runs/TIMESTAMP/                Complete snapshots of selected files before changes.
  Reuse the same --backup-dir when listing or restoring from a custom backup root.
  Each snapshot includes file hashes, permissions, ownership and symlink targets.
  The script completes the selected files' backup before any installation writes.
  Restore validates all selected originals first and saves a safety snapshot.
  BACKUP can be original, latest, a listed run name or a full backup directory.
  latest means the most recent matching pre-install snapshot; it may already be themed.
  An explicit backup restores only the components that backup contains.
  Original restore imports earlier per-component backups and adjacent .bak files.
  Keep earlier backups: missing originals cannot be reconstructed as factory defaults.
  A restore reverts installer-managed files, not the whole operating system.
  Recorded package-version mismatches stop the restore to protect upgraded frontends.
  Use one restore/remove option per run, without skip/only options or a web root.
  --restore-allmon keeps the launcher; --restore-all also reverts the launcher.
  Favorites, user/password files, Asterisk settings and fallback-ap.html are retained.

EARLIER SCRIPT BACKUPS (accepted by the matching component restore option)
  Cockpit:          /var/backups/asl3-cockpit-theme/
  ASL Web UI:       /var/backups/asl3-webui-theme/
  Allmon3 theme:    /var/backups/asl3-allmon3-theme/
  Allmon3 launcher: /var/backups/asl3-allmon3-ui/
  Dashboard: adjacent FILE.bak-TIMESTAMP copies (automatically imported).

DEFAULTS / NOTES
  Dashboard web root: /usr/share/asl3-appliance/web; public assets: /asl3/.
  Shared favorites: /var/lib/asl3-allmon3-ui/favorites.json (preserved on reruns/restores).
  Original Allmon3: /allmon3/index.html; voter page: /allmon3/voter.html.
  Set LOGO_URL to a raw HTTPS PNG URL to override the default logo download.
  Run from SSH: active Cockpit/Allmon3 services may restart; Cockpit may disconnect.
  Asterisk is not restarted. Package updates may require rerunning this script.
ASL3_USAGE
}

while (($#)); do
    case "$1" in
        --allmon-only) ALLMON_ONLY=true; shift ;;
        --remove-allmon-ui) REMOVE_ALLMON_UI=true; shift ;;
        --restore-allmon-ui)
            if (($# < 2)) || [[ -z "$2" || "$2" == --* || -n "$RESTORE_ALLMON_UI" ]]; then
                echo "--restore-allmon-ui requires one backup directory." >&2; exit 2
            fi
            RESTORE_ALLMON_UI="$2"; shift 2 ;;
        --skip-cockpit) SKIP_COCKPIT=true; shift ;;
        --skip-webui) SKIP_WEBUI=true; shift ;;
        --skip-allmon) SKIP_ALLMON=true; shift ;;
        --restore-allmon)
            if (($# < 2)) || [[ -z "$2" || "$2" == --* || -n "$RESTORE_ALLMON" ]]; then
                echo "--restore-allmon requires one backup directory." >&2; exit 2
            fi
            RESTORE_ALLMON="$2"; shift 2 ;;
        --dashboard-only) SKIP_COCKPIT=true; SKIP_WEBUI=true; SKIP_ALLMON=true; shift ;;
        --restore-webui)
            if (($# < 2)) || [[ -z "$2" || "$2" == --* || -n "$RESTORE_WEBUI" ]]; then
                echo "--restore-webui requires one backup directory." >&2; exit 2
            fi
            RESTORE_WEBUI="$2"; shift 2 ;;
        --no-restart) COCKPIT_ARGS+=(--no-restart); shift ;;
        --restore-cockpit)
            if (($# < 2)) || [[ -z "$2" || "$2" == --* ]]; then
                echo "--restore-cockpit requires a backup directory." >&2; exit 2
            fi
            if [[ -n "$RESTORE_COCKPIT" ]]; then
                echo "Specify only one Cockpit backup directory." >&2; exit 2
            fi
            RESTORE_COCKPIT="$2"; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        --*) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
        *)
            if $CUSTOM_WEB_ROOT || [[ -z "$1" ]]; then
                echo "Specify only one nonempty web directory." >&2; exit 2
            fi
            WEB_ROOT="$1"; CUSTOM_WEB_ROOT=true; shift ;;
    esac
done

if $ALLMON_ONLY && { $SKIP_ALLMON || $CUSTOM_WEB_ROOT; }; then
    echo "--allmon-only cannot be combined with --skip-allmon or a web directory." >&2; exit 2
fi
RESTORE_COUNT=0
[[ -z "$RESTORE_ALLMON_UI" ]] || RESTORE_COUNT=$((RESTORE_COUNT+1))
if $REMOVE_ALLMON_UI; then RESTORE_COUNT=$((RESTORE_COUNT+1)); fi
[[ -z "$RESTORE_COCKPIT" ]] || RESTORE_COUNT=$((RESTORE_COUNT+1))
[[ -z "$RESTORE_WEBUI" ]] || RESTORE_COUNT=$((RESTORE_COUNT+1))
[[ -z "$RESTORE_ALLMON" ]] || RESTORE_COUNT=$((RESTORE_COUNT+1))
if ((RESTORE_COUNT)); then
    if ((RESTORE_COUNT > 1)) || $SKIP_COCKPIT || $SKIP_WEBUI || $SKIP_ALLMON || $CUSTOM_WEB_ROOT || $ALLMON_ONLY; then
        echo "Use one restore option without a web directory or skip options." >&2
        exit 2
    fi
fi

# The normal install downloads the logo once; restore actions do not need the network.
DASHBOARD_LOGO_FILE=""

apply_cockpit_branding() {
    python3 - "$DASHBOARD_LOGO_FILE" "$@" <<'ASL3_COCKPIT_THEME_PY'
import argparse
import gzip
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from datetime import datetime, timezone

CSS = '/* ASL3 dashboard branding. Served by Cockpit on its own origin/port.\n * Intended for Cockpit 337+; login page and outer navigation shell.\n * Keeps Cockpit\'s own form, validation, alerts, layout and session code.\n */\n:root {\n  --ct-color-host-accent: #6f7378 !important;\n  --pf-t--global--color--brand--default: #6f7378;\n  --pf-t--global--color--brand--hover: #5f6368;\n  --pf-t--global--color--brand--clicked: #505459;\n}\n\n/* Match the dashboard\'s charcoal login, regardless of the OS theme. */\nhtml body.login-pf {\n  --color-background: #2e2e31;\n  --color-body-background: #252527;\n  --color-text: #f5f5f7;\n  --color-text-light: #c4c4cb;\n  --color-text-lighter: #c4c4cb;\n  --color-text-white: #ffffff;\n  --color-secondary-text: #f5f5f7;\n  --color-primary: #6f7378;\n  --color-primary-active: #5f6368;\n  --color-link: #c4c4cb;\n  --color-link-active: #ffffff;\n  --color-border: #48484d;\n  --color-border-light: #64646b;\n  --color-input-background: #252527;\n  --color-input: #f5f5f7;\n  --color-disabled-background: #343438;\n  --color-disabled-text: #b3b3bb;\n  --color-error-background: #3b2023;\n  --color-error: #ffb4ba;\n  background: #252527 !important;\n  color: #f5f5f7;\n  font-family: system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;\n  color-scheme: dark;\n}\n\n/* Retain Cockpit\'s responsive grid and all hidden/error/OTP states. */\nbody.login-pf #main,\nbody.login-pf #recent-hosts {\n  background-color: #2e2e31;\n  border: 1px solid #444449;\n  border-radius: 20px;\n  box-shadow: 0 12px 36px rgb(0 0 0 / 14%);\n}\nbody.login-pf #login-details {\n  background: #2e2e31;\n  color: #c4c4cb;\n  border-color: #444449;\n}\n\n/* This is the exact PNG used by the dashboard, embedded in the installer. */\nbody.login-pf #badge {\n  inline-size: 210px;\n  block-size: 200px;\n  max-inline-size: 55vw;\n  background-image: url("asl-dashboard-logo.png");\n  background-size: contain;\n  background-position: center;\n  background-repeat: no-repeat;\n}\nbody.login-pf #brand {\n  background: none;\n  color: #f5f5f7;\n  font-size: clamp(1.5rem, 4vw, 2rem);\n  font-weight: 650;\n  text-transform: none;\n  text-align: start;\n}\n#brand::before {\n  content: "AllStarLink 3 | Debian 13";\n}\nbody.login-pf #brand::after {\n  content: "Linux Administration";\n  display: block;\n  margin-block-start: 0.4rem;\n  color: #c4c4cb;\n  font-size: 1rem;\n  font-weight: 400;\n}\nbody.login-pf input.form-control {\n  border: 1px solid #64646b;\n  border-radius: 10px;\n  background: #252527;\n  color: #f5f5f7;\n  min-block-size: 2.8rem;\n}\nbody.login-pf input.form-control:focus {\n  outline: 2px solid #c4c4cb;\n  outline-offset: 2px;\n  border-color: #c4c4cb;\n}\nbody.login-pf #login-button,\nbody.login-pf #login-again {\n  background: #6f7378;\n  color: #ffffff;\n  border: 1px solid #6f7378;\n  border-radius: 12px;\n  min-block-size: 2.8rem;\n  font-weight: 600;\n}\nbody.login-pf #login-button:hover,\nbody.login-pf #login-again:hover {\n  background: #5f6368;\n  border-color: #5f6368;\n}\nbody.login-pf #login-button:disabled {\n  opacity: 0.6;\n}\nbody.login-pf a { color: #c4c4cb; }\nbody.login-pf a:hover { color: #ffffff; }\nbody.login-pf button:focus-visible,\nbody.login-pf a:focus-visible {\n  outline: 2px solid #c4c4cb;\n  outline-offset: 3px;\n}\n\n/* Cockpit modules remain responsible for their own content styles.\n * The outer navigation keeps its normal theme switch and mobile behavior. */\nhtml.index-page.pf-v6-theme-dark {\n  --ct-topnav-background: #2e2e31;\n  --pf-t--global--background--color--primary--default: #252527;\n  --pf-t--global--background--color--secondary--default: #2e2e31;\n}\nhtml.index-page .pf-v6-c-masthead {\n  background-color: var(--ct-topnav-background);\n  border-block-end: 1px solid #64646b;\n}\n\n@media (max-width: 899px) {\n  body.login-pf #badge {\n    inline-size: 147px;\n    block-size: 140px;\n    margin: 1.5rem;\n  }\n}\n\n:root{--asl-auth-logo:url("asl-dashboard-logo.png")}\n/* ASL3 shared login design. Same source embedded locally on every app origin.\n * Presentation only: native authentication, alerts, OTP and password managers\n * remain owned by Cockpit, ASL Web UI and Allmon3 respectively. */\n:root {\n  --asl-auth-bg:#252527; --asl-auth-panel:#2e2e31; --asl-auth-border:#48484d;\n  --asl-auth-text:#f5f5f7; --asl-auth-muted:#c4c4cb;\n  --asl-auth-button:#6f7378; --asl-auth-hover:#5f6368;\n  --asl-auth-width:460px; --asl-auth-radius:16px; --asl-auth-control-radius:10px;\n  --asl-auth-padding:24px; --asl-auth-logo-size:64px;\n  --asl-auth-font:system-ui,-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;\n}\n/* The existing dashboard and app headers are the visual reference. */\n.dashboard-header{grid-template-columns:var(--asl-auth-logo-size) minmax(0,1fr);gap:16px}\n.dashboard-header .brand-logo{width:var(--asl-auth-logo-size);height:var(--asl-auth-logo-size)}\n.dashboard-header .brand-copy h1{font:750 20px/1.25 var(--asl-auth-font);letter-spacing:-.02em}\n.dashboard-header .brand-copy p{font:400 16px/1.4 var(--asl-auth-font);color:var(--asl-auth-muted)}\n\n/* Full-page login surfaces; a long PAM/OTP conversation remains scrollable. */\nbody.login-pf {\n  --content-width:var(--asl-auth-width); --gap:0px;\n  display:grid; grid-template-areas:". banner ." ". login ." ". details ." ". recent .";\n  grid-template-columns:minmax(16px,1fr) minmax(0,var(--asl-auth-width)) minmax(16px,1fr);\n  grid-template-rows:repeat(4,auto); align-content:center; column-gap:0; row-gap:12px;\n  min-block-size:100vh; min-block-size:100dvh; padding-block:32px;\n  background:var(--asl-auth-bg)!important; color:var(--asl-auth-text);\n  font:400 18px/1.45 var(--asl-auth-font); color-scheme:dark;\n}\nbody.login-pf #badge{display:none} /* Same logo is placed inside the card below. */\n.asl-login {\n  display:flex; flex-direction:column; align-items:center; justify-content:center;\n  min-height:100vh; min-height:100dvh; padding:32px 16px; gap:16px;\n  background:var(--asl-auth-bg)!important; color:var(--asl-auth-text);\n  font:400 18px/1.45 var(--asl-auth-font);\n}\n.asl-login>.asl-login-logo{display:none} /* Repeated in the card\'s brand header. */\n\n/* One card geometry on all login screens, including the Allmon3 popup. */\nbody.login-pf #main, body.login-pf #recent-hosts,\n.asl-login-card, #login-panel.login-dialog, #login-modal-content {\n  box-sizing:border-box; width:100%; max-width:var(--asl-auth-width);\n  padding:var(--asl-auth-padding); border:1px solid var(--asl-auth-border);\n  border-radius:var(--asl-auth-radius); background:var(--asl-auth-panel);\n  color:var(--asl-auth-text); box-shadow:0 12px 36px rgb(0 0 0 / 20%);\n  font:400 18px/1.45 var(--asl-auth-font); text-align:left;\n}\nbody.login-pf #main{inline-size:100%;margin:0}\nbody.login-pf #recent-hosts{margin:0}\nbody.login-pf #login-details{inline-size:100%;padding:16px 24px;margin:0;border:1px solid var(--asl-auth-border);border-radius:16px;background:var(--asl-auth-panel);color:var(--asl-auth-muted)}\n.asl-login-card{display:grid;gap:20px}\n#login-panel.login-dialog{width:min(calc(100vw - 32px),var(--asl-auth-width));margin:auto!important;max-height:calc(100dvh - 32px)}\n#login-panel::backdrop{background:rgb(0 0 0 / 60%)}\n\n/* Brand block: a 64px local logo, one identity and an app-specific subtitle. */\nbody.login-pf #brand, .asl-login-card .asl-brand, .asl-auth-brand {\n  box-sizing:border-box;min-height:64px;margin:0 0 20px;padding:0 0 0 80px;\n  background-image:var(--asl-auth-logo);background-repeat:no-repeat;\n  background-position:left center;background-size:64px auto;\n  display:flex;flex-direction:column;justify-content:center;gap:4px;\n  text-align:left;text-transform:none;letter-spacing:-.02em;\n}\nbody.login-pf #brand{font-size:0;line-height:0}\nbody.login-pf #brand::before, .asl-login-card .asl-brand>div::before, .asl-auth-brand strong {\n  content:"AllStarLink 3 | Debian 13";display:block;\n  font:750 20px/1.25 var(--asl-auth-font);color:var(--asl-auth-text);letter-spacing:-.02em;\n}\nbody.login-pf #brand::after{\n  content:"Cockpit · Linux administration";display:block;margin:0;\n  font:400 16px/1.4 var(--asl-auth-font);color:var(--asl-auth-muted);letter-spacing:normal;\n}\n.asl-login-card .asl-brand{margin:0}\n.asl-login-card .asl-brand b{display:none}\n.asl-login-card .asl-brand span,.asl-auth-brand span{\n  display:block;font:400 16px/1.4 var(--asl-auth-font);color:var(--asl-auth-muted);letter-spacing:normal;\n}\n.asl-auth-brand{padding-left:0;flex-direction:row;align-items:center;justify-content:flex-start;gap:16px}\n.asl-auth-brand img{display:block;flex:0 0 64px;width:64px;height:64px;object-fit:contain;background:transparent}\n.asl-auth-brand>div{min-width:0}\n.asl-auth-brand strong{content:normal}\n\n/* Readable labels and identical fields, including the native OTP inputs. */\n:is(body.login-pf #main,.asl-login-card,#login-panel,#login-modal-content) label {\n  color:var(--asl-auth-text);font:550 18px/1.4 var(--asl-auth-font);\n}\n:is(body.login-pf #main,.asl-login-card,#login-panel,#login-modal-content) input:not([type=checkbox]):not([type=radio]):not([type=hidden]),\n:is(body.login-pf #main,.asl-login-card,#login-panel,#login-modal-content) select {\n  box-sizing:border-box;width:100%;max-width:100%;min-height:48px;padding:10px 12px;\n  font:400 18px/1.3 var(--asl-auth-font);background:var(--asl-auth-bg);color:var(--asl-auth-text);\n  border:1px solid #727279;border-radius:var(--asl-auth-control-radius);box-shadow:none;\n}\nbody.login-pf #main .control-label{display:block;min-block-size:0;padding:0;margin:0 0 6px;white-space:normal}\nbody.login-pf #main .form-group{margin:0 0 16px}\n.asl-login-card .pf-v6-c-form{gap:16px}\n.asl-login-card .pf-v6-c-form__label{padding-bottom:6px}\n#login-panel label{display:block;margin:16px 0 6px}\n#login-panel :is(.dialog-title h2),#login-modal-content .modal-title {\n  font:700 20px/1.3 var(--asl-auth-font);letter-spacing:normal;margin:0;\n}\n#login-panel .dialog-title{margin-bottom:4px}\n#login-panel>p{font-size:16px;color:var(--asl-auth-muted);margin:8px 0 0}\n\n/* Full-width primary action and matching secondary controls. */\nbody.login-pf #login-button, body.login-pf #login-again,\n.asl-login-card .pf-v6-c-button.pf-m-primary,\n#login-panel button[type=submit], #login-modal-content button[type=submit] {\n  --pf-v6-c-button--m-primary--BackgroundColor:var(--asl-auth-button);\n  --pf-v6-c-button--m-primary--Color:#fff;\n  box-sizing:border-box;width:100%;min-height:48px;block-size:auto;\n  padding:10px 14px;border:1px solid #858990;border-radius:10px;\n  background:var(--asl-auth-button);color:#fff;\n  font:650 18px/1.3 var(--asl-auth-font);box-shadow:none;\n}\nbody.login-pf #login-button:hover:enabled,.asl-login-card .pf-v6-c-button.pf-m-primary:hover:enabled,\n#login-panel button[type=submit]:hover:enabled,#login-modal-content button[type=submit]:hover:enabled{background:var(--asl-auth-hover)}\nbody.login-pf #main .login-actions{display:flex;flex-direction:column;gap:12px;align-items:stretch;padding-top:4px;margin:0}\nbody.login-pf #login-button{flex-basis:auto}\n#login-panel .actions{display:grid;grid-template-columns:1fr;gap:12px;margin-top:16px}\n#login-panel #login-cancel{font:650 18px/1.3 var(--asl-auth-font);padding:10px 14px;min-height:48px;background:transparent;border:1px solid var(--asl-auth-muted);color:var(--asl-auth-text);border-radius:10px}\nbody.login-pf #login-password-toggle{min-width:48px;min-height:48px;border:1px solid #727279;border-radius:10px;background:var(--asl-auth-bg);color:var(--asl-auth-text)}\n:is(body.login-pf #main,.asl-login-card,#login-panel,#login-modal-content) :is(input,select,button,a):focus-visible{outline:3px solid var(--asl-auth-text);outline-offset:3px}\n:is(body.login-pf #main,.asl-login-card,#login-panel,#login-modal-content) button:disabled{opacity:.6}\n.asl-login-foot{font:400 16px/1.45 var(--asl-auth-font);color:var(--asl-auth-muted);width:100%;max-width:460px;margin:0;text-align:center}\n\n/* Match stock Allmon3\'s login dialog without changing its form or callbacks. */\n#loginModal .modal-dialog{width:100%;max-width:492px;padding:16px;margin:0 auto;min-height:100%;display:flex;align-items:center}\n#loginModal #loginBox{width:100%;min-width:0}\n#login-modal-content .modal-header{padding:0 0 12px;border:0}\n#login-modal-content .modal-body{padding:0}\n#login-modal-content .modal-footer{padding:16px 0 0;border:0;display:grid;grid-template-columns:1fr;gap:12px}\n#login-modal-content .modal-footer>*{margin:0;width:100%;min-height:48px;border-radius:10px;font:650 18px/1.3 var(--asl-auth-font)}\n#login-modal-content .row{display:flex;flex-direction:column;align-items:stretch!important;margin:0 0 16px;gap:6px}\n#login-modal-content :is(.col-4,.col-6){width:100%;max-width:100%;padding:0;text-align:left!important}\n#login-modal-content br{display:none}\n@media(max-width:479px){\n  :root{--asl-auth-padding:20px}\n  body.login-pf{padding-block:16px}\n  .asl-login{padding-block:16px}\n}\n'
LOGO_FILE = sys.argv.pop(1)
FILES = ('branding.css', 'asl-dashboard-logo.png', 'favicon.ico', 'apple-touch-icon.png')
DEFAULT_THEME_JS = '/* Initial Cockpit theme. Keep explicit Light/Dark choices and the native switch. */\n(function () {\n    "use strict";\n    const key = "shell:style";\n    const marker = "asl3:dark-default:v1";\n    let storage;\n    try {\n        storage = window.localStorage;\n        storage.getItem(key);\n    } catch (error) {\n        try { storage = window.sessionStorage; storage.getItem(key); }\n        catch (error) { return; }\n    }\n    try {\n        let theme = storage.getItem(key);\n        // Migrate a previously automatic theme once, then honor later choices.\n        if (theme === null || (theme === "auto" && storage.getItem(marker) !== "1")) {\n            theme = "dark";\n            storage.setItem(key, theme);\n        }\n        storage.setItem(marker, "1");\n        const dark = theme === "dark" || (theme === "auto" &&\n            window.matchMedia("(prefers-color-scheme: dark)").matches);\n        document.documentElement.classList.toggle("pf-v6-theme-dark", dark);\n    } catch (error) {\n        // A preference failure must never block Cockpit\'s login or navigation.\n    }\n})();\n'
THEME_START = '<!-- ASL3 Cockpit dark default: begin -->'
THEME_END = '<!-- ASL3 Cockpit dark default: end -->'
EXTRA_ALLOWED = {
    '/usr/share/cockpit/static/login.html', '/usr/share/cockpit/static/login.html.gz',
    '/usr/share/cockpit/static/asl3-default-theme.js',
    '/usr/share/cockpit/shell/index.html', '/usr/share/cockpit/shell/index.html.gz',
    '/usr/share/cockpit/shell/shell.html', '/usr/share/cockpit/shell/shell.html.gz',
    '/usr/share/cockpit/shell/asl3-default-theme.js',
}

def remove_icon_links(html):
    def keep(match):
        rel = re.search(r"\brel\s*=\s*([\"'])(.*?)\1", match.group(), flags=re.I)
        tokens = rel.group(2).lower().split() if rel else []
        return '' if any(t in ('icon','apple-touch-icon','apple-touch-icon-precomposed') for t in tokens) else match.group()
    return re.sub(r'<link\b[^>]*>', keep, html, flags=re.I)

def plan_dark_default():
    login = '/usr/share/cockpit/static/login.html'
    shell = [name for name in ['/usr/share/cockpit/shell/index.html', '/usr/share/cockpit/shell/shell.html'] if system_path(name).is_file()]
    if not system_path(login).exists() and not shell:
        print('Cockpit entry pages not found; only branding will be installed.')
        return {}
    if not system_path(login).is_file() or not shell:
        raise RuntimeError('Unrecognized Cockpit entry pages; cannot safely set its default theme.')
    writes = {}
    for name in [login, *shell]:
        file = system_path(name)
        if file.is_symlink() or file.parent.is_symlink():
            raise RuntimeError('Cockpit entry page is a symlink; review it first: '+name)
        html = file.read_bytes().decode('utf-8')
        if html.count(THEME_START)!=html.count(THEME_END) or html.count(THEME_START)>1:
            raise RuntimeError('Incomplete Cockpit default-theme markers: '+name)
        plain = re.sub(re.escape(THEME_START)+r'.*?'+re.escape(THEME_END)+r'\n?', '',html,flags=re.S)
        plain = remove_icon_links(plain)
        plain = re.sub(r'<title\b[^>]*>.*?</title\s*>', '<title>AllStarLink 3 | Debian 13 · Linux Admin</title>', plain, count=1, flags=re.I|re.S)
        heads = list(re.finditer(r'<head(?:\s[^>]*)?>',plain,flags=re.I))
        if len(heads)!=1:
            raise RuntimeError('Expected one head in Cockpit entry page: '+name)
        src = 'cockpit/static/asl3-default-theme.js' if name==login else 'asl3-default-theme.js'
        icon = 'cockpit/static/favicon.ico' if name==login else '../../static/favicon.ico'
        tag = ('\n'+THEME_START+'\n<link rel="icon" type="image/png" href="'+icon+'?v=dashboard-4">\n'
               '<link rel="apple-touch-icon" href="'+icon+'?v=dashboard-4">\n'
               '<script src="'+src+'"></script>\n'+THEME_END+'\n')
        offset = heads[0].end()
        patched = (plain[:offset]+tag+plain[offset:]).encode()
        writes[name] = patched
        if system_path(name+'.gz').exists():
            writes[name+'.gz'] = gzip.compress(patched,mtime=0)
        script = str(Path(name).parent/'asl3-default-theme.js')
        writes[script] = DEFAULT_THEME_JS.encode()
    return writes


parser = argparse.ArgumentParser(description='Apply ASL3 dashboard branding to Cockpit 337+.')
parser.add_argument('--restore', metavar='BACKUP_DIRECTORY', help='restore branding from a backup printed during installation')
parser.add_argument('--no-restart', action='store_true', help='leave Cockpit running; restart it separately to activate branding')
args = parser.parse_args()
# DESTDIR is for offline packaging/tests; it never restarts the host service.
staging = os.environ.get('DESTDIR', '')
if staging and (not Path(staging).is_absolute() or Path(staging).resolve() == Path('/')):
    sys.exit('DESTDIR must be an absolute staging directory other than /.')
if not staging and os.geteuid() != 0:
    sys.exit('Run from SSH with: sudo bash dashboard.sh')
def system_path(path):
    return Path(staging + path)

def atomic_copy(src, dst):
    # Replace the directory entry, never follow a distro logo/favicon symlink.
    temporary = dst.parent / ('.asl3-theme-' + str(os.getpid()) + '-' + dst.name)
    try:
        shutil.copy2(src, temporary, follow_symlinks=False)
        os.replace(temporary, dst)
    finally:
        if temporary.is_symlink() or temporary.exists():
            temporary.unlink()

def restore(backup):
    manifest = json.loads((backup/'manifest.json').read_text())
    location = manifest['target']
    if not re.fullmatch(r'/etc/cockpit/branding|/usr/share/cockpit/branding/debian(?:-[a-zA-Z0-9_.-]+)?', location):
        raise RuntimeError('Unrecognized branding target in backup.')
    target = system_path(location)
    target.mkdir(parents=True, exist_ok=True)
    saved_files = manifest['files']
    if set(saved_files) != set(FILES):
        raise RuntimeError('Backup manifest does not match this installer.')
    extras = manifest.get('extra_files', {})
    if not isinstance(extras,dict) or not set(extras).issubset(EXTRA_ALLOWED):
        raise RuntimeError('Unrecognized Cockpit default-theme paths in backup.')
    for name,present in extras.items():
        source = backup/'extra_originals'/name.lstrip('/')
        if present and not (source.exists() or source.is_symlink()):
            raise RuntimeError('Missing Cockpit entry-page backup: '+name)
        if not system_path(name).parent.is_dir() or system_path(name).parent.is_symlink():
            raise RuntimeError('Cockpit restore directory has changed: '+name)
    # Validate all originals before restoring any of them.
    for name, present in saved_files.items():
        source = backup/'originals'/name
        if present and not (source.exists() or source.is_symlink()):
            raise RuntimeError('Missing backup original: '+name)
    for name, present in saved_files.items():
        destination = target/name
        if present:
            atomic_copy(backup/'originals'/name, destination)
        elif destination.exists() or destination.is_symlink():
            destination.unlink()
    for name,present in extras.items():
        destination = system_path(name)
        if present:
            atomic_copy(backup/'extra_originals'/name.lstrip('/'),destination)
        elif destination.exists() or destination.is_symlink():
            destination.unlink()
    return target

def reload_service():
    if staging or args.no_restart:
        print('Cockpit was not restarted. Apply later: sudo systemctl try-restart cockpit.service')
        return
    if not shutil.which('systemctl'):
        print('Restart Cockpit separately to activate branding.')
        return
    active = subprocess.run(['systemctl','is-active','--quiet','cockpit.service']).returncode == 0
    if active:
        result = subprocess.run(['systemctl','try-restart','cockpit.service'])
        if result.returncode:
            print('Branding is saved; Cockpit restart failed. Check systemctl status cockpit.service.',file=sys.stderr)
        else:
            print('Cockpit restarted. Existing Cockpit browser sessions may need to reconnect.')
    else:
        print('Cockpit service is inactive; its next socket-activated start will load the branding.')

try:
    if args.restore:
        backup = Path(args.restore).resolve()
        target = restore(backup)
        print('Previous branding restored:',target)
        reload_service()
        sys.exit(0)

    if not system_path('/usr/share/cockpit').is_dir():
        raise RuntimeError('Cockpit is not installed: /usr/share/cockpit is missing.')
    result = subprocess.run(['dpkg-query','-W','-f=${Version}','cockpit-ws'],text=True,capture_output=True)
    if result.returncode:
        raise RuntimeError('Could not identify the installed cockpit-ws package.')
    version = result.stdout.strip()
    match = re.match(r'(?:\d+:)?(\d+)',version)
    if not match or int(match.group(1)) < 337:
        raise RuntimeError('This skin supports Cockpit 337 and newer. Installed: '+version)
    major = int(match.group(1))
    if major >= 347:
        location = '/etc/cockpit/branding'
        legacy = False
    else:
        # Older Cockpit ignores /etc/cockpit/branding. Determine its Debian variant.
        info = {}
        for line in system_path('/etc/os-release').read_text().splitlines():
            if '=' in line and not line.lstrip().startswith('#'):
                key,value = line.split('=',1);info[key] = value.strip().strip('"').strip("'")
        if info.get('ID') != 'debian':
            raise RuntimeError('For Cockpit 337-346 this installer supports Debian only.')
        variant = info.get('VARIANT_ID','')
        if variant and not re.fullmatch(r'[a-zA-Z0-9_.-]+',variant):
            raise RuntimeError('Unexpected VARIANT_ID in os-release.')
        specific = '/usr/share/cockpit/branding/debian-'+variant
        location = specific if variant and system_path(specific).is_dir() else '/usr/share/cockpit/branding/debian'
        legacy = True
    target = system_path(location)
    if target.is_symlink():
        raise RuntimeError('Branding directory is a symlink; review it before installation: '+str(target))
    logo = Path(LOGO_FILE).read_bytes()
    if not logo.startswith(b'\x89PNG\r\n\x1a\n'):
        raise RuntimeError('Downloaded dashboard logo failed validation.')
    theme_writes = plan_dark_default()
    stamp = datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ')
    backup_root = system_path('/var/backups/asl3-cockpit-theme')
    backup_root.mkdir(mode=0o700,parents=True,exist_ok=True)
    backup = backup_root/(stamp+'-'+str(os.getpid()))
    backup.mkdir(mode=0o700)
    (backup/'originals').mkdir(mode=0o700)
    target.mkdir(mode=0o755,parents=True,exist_ok=True)
    manifest = {'target':location,'cockpit_version':version,'files':{}}
    for name in FILES:
        current = target/name
        if current.is_dir():
            raise RuntimeError('Expected a file but found a directory: '+str(current))
        present = current.exists() or current.is_symlink()
        manifest['files'][name] = present
        if present:
            shutil.copy2(current,backup/'originals'/name,follow_symlinks=False)
    manifest['extra_files'] = {}
    for name in theme_writes:
        current = system_path(name)
        if current.is_dir():
            raise RuntimeError('Expected a Cockpit file: '+name)
        present = current.exists() or current.is_symlink()
        manifest['extra_files'][name] = present
        if present:
            destination = backup/'extra_originals'/name.lstrip('/')
            destination.parent.mkdir(parents=True,exist_ok=True)
            shutil.copy2(current,destination,follow_symlinks=False)
    (backup/'manifest.json').write_text(json.dumps(manifest,indent=2)+'\n')
    print('Cockpit version:',version)
    print('Branding directory:',target)
    print('Backup:',backup)
    try:
        with tempfile.TemporaryDirectory(prefix='asl3-cockpit-skin-') as work:
            work = Path(work)
            (work/'branding.css').write_text(CSS)
            (work/'asl-dashboard-logo.png').write_bytes(logo)
            # Cockpit itself uses PNG-backed favicon.ico symlinks on Debian.
            # PNG content is valid here; no distro image/symlink target is modified.
            (work/'favicon.ico').write_bytes(logo)
            (work/'apple-touch-icon.png').write_bytes(logo)
            for name in FILES:
                os.chmod(work/name,0o644)
                atomic_copy(work/name,target/name)
            for number,(name,data) in enumerate(theme_writes.items()):
                source = work/('dark-default-'+str(number))
                source.write_bytes(data);os.chmod(source,0o644)
                atomic_copy(source,system_path(name))
    except Exception:
        restore(backup)
        raise
    print('Installed ASL3 charcoal login and matching navigation accent.')
    if theme_writes:
        print('Cockpit defaults to Dark for new or previously automatic browser settings; explicit Light/Dark choices are preserved.')
        print('Cockpit package updates may replace its entry pages; rerun dashboard.sh to restore the default.')
    print('The downloaded dashboard logo is stored locally; browsers do not request it from GitHub.')
    if legacy:
        print('Cockpit 337-346: package upgrades may replace branding. Rerun this script if that happens.')
    print('Undo Cockpit branding: sudo bash dashboard.sh --restore-cockpit '+str(backup))
    reload_service()
    print('Open Cockpit on port 9090 and hard-refresh with Ctrl+Shift+R.')
except Exception as error:
    sys.exit('ERROR: '+str(error))

ASL3_COCKPIT_THEME_PY
}


apply_webui_branding() {
    python3 - "$DASHBOARD_LOGO_FILE" "$@" <<'ASL3_WEBUI_THEME_PY'
import argparse
from datetime import datetime, timezone
from html.parser import HTMLParser
import json
import os
from pathlib import Path
import re
import shutil
import sys
import tempfile

CSS = '/* ASL3 dashboard theme for ASL Web UI\'s PatternFly 6 frontend.\n * Presentation only: controls, warnings, validation and responsive layout\n * remain managed by the original application.\n */\n:root,\n:root.pf-v6-theme-dark {\n  --asl-shell-bg: #252527;\n  --asl-shell-bg-2: #2e2e31;\n  --asl-shell-fg: #f5f5f7;\n  --asl-shell-muted: #c4c4cb;\n  --asl-shell-hover: #414146;\n  --asl-shell-current: #343438;\n  --asl-shell-accent: #c4c4cb;\n  --pf-t--global--color--brand--default: #6f7378;\n  --pf-t--global--color--brand--hover: #5f6368;\n  --pf-t--global--color--brand--clicked: #505459;\n  --pf-t--global--border--radius--medium: 16px;\n  --pf-t--global--border--radius--large: 20px;\n}\n:root.pf-v6-theme-dark {\n  --pf-t--global--background--color--primary--default: #2e2e31;\n  --pf-t--global--background--color--secondary--default: #252527;\n  --pf-t--global--text--color--regular: #f5f5f7;\n  --pf-t--global--text--color--subtle: #c4c4cb;\n  --pf-t--global--border--color--default: #48484d;\n}\nbody {\n  font-family: system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;\n}\n.asl-login {\n  background: #252527;\n}\n.asl-login-card {\n  border: 1px solid #48484d;\n  box-shadow: 0 12px 36px rgb(0 0 0 / 14%);\n}\n.asl-login-logo {\n  width: min(210px, calc(100vw - 32px));\n  height: auto;\n  padding: 0;\n  background: transparent;\n  border-radius: 0;\n  box-shadow: none;\n}\n.asl-logo {\n  height: 42px;\n  width: auto;\n  padding: 0;\n  background: transparent;\n  border-radius: 0;\n}\n.asl-login-foot { color: #c4c4cb; }\n.pf-v6-c-masthead.asl-masthead {\n  --pf-v6-c-masthead--BorderBlockEndColor: #48484d;\n}\n.pf-v6-c-page__sidebar.asl-sidebar {\n  --pf-v6-c-page__sidebar--BorderInlineEndColor: #48484d;\n}\n.asl-nav-link {\n  border-radius: 10px;\n  min-height: 44px;\n}\n.pf-v6-c-button.pf-m-primary {\n  --pf-v6-c-button--m-primary--BackgroundColor: #6f7378;\n  --pf-v6-c-button--m-primary--hover--BackgroundColor: #5f6368;\n  --pf-v6-c-button--m-primary--Color: #ffffff;\n  border-radius: 10px;\n}\n\n/* Skin all page surfaces and the login box, including on a light-mode OS. */\n:root { color-scheme: dark; }\nbody, #root,\n.pf-v6-c-page,\n.pf-v6-c-page__main,\n.pf-v6-c-page__main-container,\n.pf-v6-c-page__main-section {\n  background-color: #252527;\n  color: #f5f5f7;\n}\n.pf-v6-c-card {\n  --pf-v6-c-card--BackgroundColor: #2e2e31;\n  background-color: #2e2e31;\n  border-color: #48484d;\n}\n.asl-login-card {\n  background-color: #2e2e31;\n  color: #f5f5f7;\n}\n\n:root{--asl-auth-logo:url("__ASL_AUTH_LOGO__")}\n/* ASL3 shared login design. Same source embedded locally on every app origin.\n * Presentation only: native authentication, alerts, OTP and password managers\n * remain owned by Cockpit, ASL Web UI and Allmon3 respectively. */\n:root {\n  --asl-auth-bg:#252527; --asl-auth-panel:#2e2e31; --asl-auth-border:#48484d;\n  --asl-auth-text:#f5f5f7; --asl-auth-muted:#c4c4cb;\n  --asl-auth-button:#6f7378; --asl-auth-hover:#5f6368;\n  --asl-auth-width:460px; --asl-auth-radius:16px; --asl-auth-control-radius:10px;\n  --asl-auth-padding:24px; --asl-auth-logo-size:64px;\n  --asl-auth-font:system-ui,-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;\n}\n/* The existing dashboard and app headers are the visual reference. */\n.dashboard-header{grid-template-columns:var(--asl-auth-logo-size) minmax(0,1fr);gap:16px}\n.dashboard-header .brand-logo{width:var(--asl-auth-logo-size);height:var(--asl-auth-logo-size)}\n.dashboard-header .brand-copy h1{font:750 20px/1.25 var(--asl-auth-font);letter-spacing:-.02em}\n.dashboard-header .brand-copy p{font:400 16px/1.4 var(--asl-auth-font);color:var(--asl-auth-muted)}\n\n/* Full-page login surfaces; a long PAM/OTP conversation remains scrollable. */\nbody.login-pf {\n  --content-width:var(--asl-auth-width); --gap:0px;\n  display:grid; grid-template-areas:". banner ." ". login ." ". details ." ". recent .";\n  grid-template-columns:minmax(16px,1fr) minmax(0,var(--asl-auth-width)) minmax(16px,1fr);\n  grid-template-rows:repeat(4,auto); align-content:center; column-gap:0; row-gap:12px;\n  min-block-size:100vh; min-block-size:100dvh; padding-block:32px;\n  background:var(--asl-auth-bg)!important; color:var(--asl-auth-text);\n  font:400 18px/1.45 var(--asl-auth-font); color-scheme:dark;\n}\nbody.login-pf #badge{display:none} /* Same logo is placed inside the card below. */\n.asl-login {\n  display:flex; flex-direction:column; align-items:center; justify-content:center;\n  min-height:100vh; min-height:100dvh; padding:32px 16px; gap:16px;\n  background:var(--asl-auth-bg)!important; color:var(--asl-auth-text);\n  font:400 18px/1.45 var(--asl-auth-font);\n}\n.asl-login>.asl-login-logo{display:none} /* Repeated in the card\'s brand header. */\n\n/* One card geometry on all login screens, including the Allmon3 popup. */\nbody.login-pf #main, body.login-pf #recent-hosts,\n.asl-login-card, #login-panel.login-dialog, #login-modal-content {\n  box-sizing:border-box; width:100%; max-width:var(--asl-auth-width);\n  padding:var(--asl-auth-padding); border:1px solid var(--asl-auth-border);\n  border-radius:var(--asl-auth-radius); background:var(--asl-auth-panel);\n  color:var(--asl-auth-text); box-shadow:0 12px 36px rgb(0 0 0 / 20%);\n  font:400 18px/1.45 var(--asl-auth-font); text-align:left;\n}\nbody.login-pf #main{inline-size:100%;margin:0}\nbody.login-pf #recent-hosts{margin:0}\nbody.login-pf #login-details{inline-size:100%;padding:16px 24px;margin:0;border:1px solid var(--asl-auth-border);border-radius:16px;background:var(--asl-auth-panel);color:var(--asl-auth-muted)}\n.asl-login-card{display:grid;gap:20px}\n#login-panel.login-dialog{width:min(calc(100vw - 32px),var(--asl-auth-width));margin:auto!important;max-height:calc(100dvh - 32px)}\n#login-panel::backdrop{background:rgb(0 0 0 / 60%)}\n\n/* Brand block: a 64px local logo, one identity and an app-specific subtitle. */\nbody.login-pf #brand, .asl-login-card .asl-brand, .asl-auth-brand {\n  box-sizing:border-box;min-height:64px;margin:0 0 20px;padding:0 0 0 80px;\n  background-image:var(--asl-auth-logo);background-repeat:no-repeat;\n  background-position:left center;background-size:64px auto;\n  display:flex;flex-direction:column;justify-content:center;gap:4px;\n  text-align:left;text-transform:none;letter-spacing:-.02em;\n}\nbody.login-pf #brand{font-size:0;line-height:0}\nbody.login-pf #brand::before, .asl-login-card .asl-brand>div::before, .asl-auth-brand strong {\n  content:"AllStarLink 3 | Debian 13";display:block;\n  font:750 20px/1.25 var(--asl-auth-font);color:var(--asl-auth-text);letter-spacing:-.02em;\n}\nbody.login-pf #brand::after{\n  content:"Cockpit · Linux administration";display:block;margin:0;\n  font:400 16px/1.4 var(--asl-auth-font);color:var(--asl-auth-muted);letter-spacing:normal;\n}\n.asl-login-card .asl-brand{margin:0}\n.asl-login-card .asl-brand b{display:none}\n.asl-login-card .asl-brand span,.asl-auth-brand span{\n  display:block;font:400 16px/1.4 var(--asl-auth-font);color:var(--asl-auth-muted);letter-spacing:normal;\n}\n.asl-auth-brand{padding-left:0;flex-direction:row;align-items:center;justify-content:flex-start;gap:16px}\n.asl-auth-brand img{display:block;flex:0 0 64px;width:64px;height:64px;object-fit:contain;background:transparent}\n.asl-auth-brand>div{min-width:0}\n.asl-auth-brand strong{content:normal}\n\n/* Readable labels and identical fields, including the native OTP inputs. */\n:is(body.login-pf #main,.asl-login-card,#login-panel,#login-modal-content) label {\n  color:var(--asl-auth-text);font:550 18px/1.4 var(--asl-auth-font);\n}\n:is(body.login-pf #main,.asl-login-card,#login-panel,#login-modal-content) input:not([type=checkbox]):not([type=radio]):not([type=hidden]),\n:is(body.login-pf #main,.asl-login-card,#login-panel,#login-modal-content) select {\n  box-sizing:border-box;width:100%;max-width:100%;min-height:48px;padding:10px 12px;\n  font:400 18px/1.3 var(--asl-auth-font);background:var(--asl-auth-bg);color:var(--asl-auth-text);\n  border:1px solid #727279;border-radius:var(--asl-auth-control-radius);box-shadow:none;\n}\nbody.login-pf #main .control-label{display:block;min-block-size:0;padding:0;margin:0 0 6px;white-space:normal}\nbody.login-pf #main .form-group{margin:0 0 16px}\n.asl-login-card .pf-v6-c-form{gap:16px}\n.asl-login-card .pf-v6-c-form__label{padding-bottom:6px}\n#login-panel label{display:block;margin:16px 0 6px}\n#login-panel :is(.dialog-title h2),#login-modal-content .modal-title {\n  font:700 20px/1.3 var(--asl-auth-font);letter-spacing:normal;margin:0;\n}\n#login-panel .dialog-title{margin-bottom:4px}\n#login-panel>p{font-size:16px;color:var(--asl-auth-muted);margin:8px 0 0}\n\n/* Full-width primary action and matching secondary controls. */\nbody.login-pf #login-button, body.login-pf #login-again,\n.asl-login-card .pf-v6-c-button.pf-m-primary,\n#login-panel button[type=submit], #login-modal-content button[type=submit] {\n  --pf-v6-c-button--m-primary--BackgroundColor:var(--asl-auth-button);\n  --pf-v6-c-button--m-primary--Color:#fff;\n  box-sizing:border-box;width:100%;min-height:48px;block-size:auto;\n  padding:10px 14px;border:1px solid #858990;border-radius:10px;\n  background:var(--asl-auth-button);color:#fff;\n  font:650 18px/1.3 var(--asl-auth-font);box-shadow:none;\n}\nbody.login-pf #login-button:hover:enabled,.asl-login-card .pf-v6-c-button.pf-m-primary:hover:enabled,\n#login-panel button[type=submit]:hover:enabled,#login-modal-content button[type=submit]:hover:enabled{background:var(--asl-auth-hover)}\nbody.login-pf #main .login-actions{display:flex;flex-direction:column;gap:12px;align-items:stretch;padding-top:4px;margin:0}\nbody.login-pf #login-button{flex-basis:auto}\n#login-panel .actions{display:grid;grid-template-columns:1fr;gap:12px;margin-top:16px}\n#login-panel #login-cancel{font:650 18px/1.3 var(--asl-auth-font);padding:10px 14px;min-height:48px;background:transparent;border:1px solid var(--asl-auth-muted);color:var(--asl-auth-text);border-radius:10px}\nbody.login-pf #login-password-toggle{min-width:48px;min-height:48px;border:1px solid #727279;border-radius:10px;background:var(--asl-auth-bg);color:var(--asl-auth-text)}\n:is(body.login-pf #main,.asl-login-card,#login-panel,#login-modal-content) :is(input,select,button,a):focus-visible{outline:3px solid var(--asl-auth-text);outline-offset:3px}\n:is(body.login-pf #main,.asl-login-card,#login-panel,#login-modal-content) button:disabled{opacity:.6}\n.asl-login-foot{font:400 16px/1.45 var(--asl-auth-font);color:var(--asl-auth-muted);width:100%;max-width:460px;margin:0;text-align:center}\n\n/* Match stock Allmon3\'s login dialog without changing its form or callbacks. */\n#loginModal .modal-dialog{width:100%;max-width:492px;padding:16px;margin:0 auto;min-height:100%;display:flex;align-items:center}\n#loginModal #loginBox{width:100%;min-width:0}\n#login-modal-content .modal-header{padding:0 0 12px;border:0}\n#login-modal-content .modal-body{padding:0}\n#login-modal-content .modal-footer{padding:16px 0 0;border:0;display:grid;grid-template-columns:1fr;gap:12px}\n#login-modal-content .modal-footer>*{margin:0;width:100%;min-height:48px;border-radius:10px;font:650 18px/1.3 var(--asl-auth-font)}\n#login-modal-content .row{display:flex;flex-direction:column;align-items:stretch!important;margin:0 0 16px;gap:6px}\n#login-modal-content :is(.col-4,.col-6){width:100%;max-width:100%;padding:0;text-align:left!important}\n#login-modal-content br{display:none}\n@media(max-width:479px){\n  :root{--asl-auth-padding:20px}\n  body.login-pf{padding-block:16px}\n  .asl-login{padding-block:16px}\n}\n'
LOGO_FILE = sys.argv.pop(1)
LOCATION = '/usr/share/asl-web-ui/www'
STYLE = 'dashboard-theme.css'
THEME_SCRIPT = 'dashboard-theme.js'
THEME_JS = '/* Keep ASL Web UI\'s native PatternFly dark palette active across OS changes. */\n(function () {\n    "use strict";\n    const root = document.documentElement;\n    function applyDarkTheme() {\n        if (!root.classList.contains("pf-v6-theme-dark")) {\n            root.classList.add("pf-v6-theme-dark");\n        }\n    }\n    applyDarkTheme();\n    // The application follows the OS color scheme. Reapply this site\'s skin\n    // when its own listener changes that class; no application controls change.\n    new MutationObserver(applyDarkTheme).observe(root, {\n        attributes: true,\n        attributeFilter: ["class"]\n    });\n})();\n'
START = '<!-- ASL3 dashboard theme: begin -->'
END = '<!-- ASL3 dashboard theme: end -->'
parser = argparse.ArgumentParser(description='Apply matching ASL Web UI frontend branding.')
parser.add_argument('--restore', metavar='BACKUP_DIRECTORY')
args = parser.parse_args()
staging = os.environ.get('DESTDIR', '')
if staging and (not Path(staging).is_absolute() or Path(staging).resolve() == Path('/')):
    sys.exit('DESTDIR must be an absolute staging directory other than /.')
if not staging and os.geteuid() != 0:
    sys.exit('Run from SSH with: sudo bash dashboard.sh')
def system_path(path):
    return Path(staging + path)

def atomic_copy(src, dst):
    temporary = dst.parent / ('.asl3-theme-' + str(os.getpid()) + '-' + dst.name)
    try:
        shutil.copy2(src, temporary, follow_symlinks=False)
        os.replace(temporary, dst)
    finally:
        if temporary.is_symlink() or temporary.exists():
            temporary.unlink()

def allowed_name(name):
    return name in ('index.html', STYLE, THEME_SCRIPT) or re.fullmatch(r'assets/logo-[a-zA-Z0-9_-]+\.png',name)

def restore(backup):
    manifest = json.loads((backup/'manifest.json').read_text())
    if manifest.get('target') != LOCATION:
        raise RuntimeError('Unexpected target in ASL Web UI backup.')
    files = manifest['files']
    if not isinstance(files,dict) or not {'index.html', STYLE}.issubset(files) or not all(allowed_name(n) for n in files):
        raise RuntimeError('Unrecognized file paths in ASL Web UI backup.')
    target = system_path(LOCATION)
    for name,present in files.items():
        source = backup/'originals'/name
        if present and not (source.exists() or source.is_symlink()):
            raise RuntimeError('Missing backup original: '+name)
    # Restore image and stylesheet before removing their HTML reference.
    for name,present in sorted(files.items(),key=lambda item:item[0]=='index.html'):
        destination = target/name
        if not destination.parent.is_dir():
            raise RuntimeError('Destination directory is missing: '+str(destination.parent))
        if present:
            atomic_copy(backup/'originals'/name,destination)
        elif destination.exists() or destination.is_symlink():
            destination.unlink()
    return target

def remove_icon_links(html):
    def keep(match):
        rel = re.search(r"\brel\s*=\s*([\"'])(.*?)\1", match.group(), flags=re.I)
        tokens = rel.group(2).lower().split() if rel else []
        return '' if any(t in ('icon','apple-touch-icon','apple-touch-icon-precomposed') for t in tokens) else match.group()
    return re.sub(r'<link\b[^>]*>', keep, html, flags=re.I)

class FrontendHTML(HTMLParser):
    def __init__(self):
        super().__init__();self.scripts=[];self.styles=[];self.generator='';self.root=False
    def handle_starttag(self,tag,pairs):
        a=dict(pairs)
        if tag=='script' and 'src' in a:self.scripts.append(a['src'])
        if tag=='link' and a.get('rel')=='stylesheet':self.styles.append(a.get('href',''))
        if tag=='meta' and a.get('name')=='generator':self.generator=a.get('content','')
        if a.get('id')=='root':self.root=True

try:
    if args.restore:
        target = restore(Path(args.restore).resolve())
        print('Previous ASL Web UI branding restored:',target)
        print('Hard-refresh ASL Web UI with Ctrl+Shift+R; no service restart is required.')
        sys.exit(0)
    target = system_path(LOCATION)
    if target.is_symlink() or (target/'assets').is_symlink():
        raise RuntimeError('ASL Web UI frontend or assets directory is a symlink; review it first.')
    # Check the installed frontend before touching any file. Unknown layouts
    # are refused rather than editing generated JavaScript speculatively.
    html = (target/'index.html').read_text()
    document = FrontendHTML();document.feed(html)
    if not (document.generator.startswith('asl-web-ui ') and document.root and
            [name.split('?',1)[0] for name in document.scripts] in (['app.js'],['app.js',THEME_SCRIPT],[THEME_SCRIPT,'app.js']) and 'app.css' in document.styles):
        raise RuntimeError('Unrecognized ASL Web UI frontend layout. No branding was changed.')
    js = (target/'app.js').read_text()
    app_css = (target/'app.css').read_text()
    if not all(token in app_css for token in ('.asl-login', '.asl-logo', '.asl-sidebar', '.asl-masthead')):
        raise RuntimeError('Unrecognized ASL Web UI style classes. No branding was changed.')
    logos = sorted(set(re.findall(r'assets/logo-[A-Za-z0-9_-]+\.png',js)))
    if len(logos)!=1 or not (target/logos[0]).is_file():
        raise RuntimeError('Could not identify the ASL Web UI logo asset. No branding was changed.')
    logo_name = logos[0]
    logo = Path(LOGO_FILE).read_bytes()
    if not logo.startswith(b'\x89PNG\r\n\x1a\n'):
        raise RuntimeError('Downloaded dashboard logo failed validation.')
    if html.count(START)!=html.count(END) or html.count(START)>1:
        raise RuntimeError('Existing theme markers are incomplete. No branding was changed.')
    plain_html = re.sub(re.escape(START)+r'.*?'+re.escape(END)+r'\n?', '',html,flags=re.S)
    if len(re.findall(r'</head\s*>',plain_html,flags=re.I))!=1:
        raise RuntimeError('Expected one HTML head element. No branding was changed.')
    plain_html = remove_icon_links(plain_html)
    plain_html = re.sub(r'<title\b[^>]*>.*?</title\s*>', '<title>AllStarLink 3 | Debian 13 · Node Admin</title>', plain_html, count=1, flags=re.I|re.S)
    tag = START+'\n<link rel="stylesheet" href="'+STYLE+'?v=uniform-login-1">\n<script src="'+THEME_SCRIPT+'?v=uniform-login-1"></script>\n'+END+'\n'
    tag = tag.replace(START+'\n', START+'\n<link rel="icon" type="image/png" href="'+logo_name+'?v=dashboard-4">\n<link rel="apple-touch-icon" href="'+logo_name+'?v=dashboard-4">\n', 1)
    updated_html = re.sub(r'</head\s*>',lambda match:tag+match.group(),plain_html,count=1,flags=re.I)
    files = ('index.html',STYLE,THEME_SCRIPT,logo_name)
    stamp = datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ')
    backup_root = system_path('/var/backups/asl3-webui-theme')
    backup_root.mkdir(mode=0o700,parents=True,exist_ok=True)
    backup = backup_root/(stamp+'-'+str(os.getpid()));backup.mkdir(mode=0o700)
    (backup/'originals').mkdir(mode=0o700)
    manifest = {'target':LOCATION,'generator':document.generator,'files':{}}
    for name in files:
        current = target/name
        if current.is_dir():raise RuntimeError('Expected a frontend file: '+str(current))
        present = current.exists() or current.is_symlink()
        manifest['files'][name] = present
        if present:
            dest = backup/'originals'/name;dest.parent.mkdir(parents=True,exist_ok=True)
            shutil.copy2(current,dest,follow_symlinks=False)
    (backup/'manifest.json').write_text(json.dumps(manifest,indent=2)+'\n')
    print('ASL Web UI backup:',backup)
    try:
        with tempfile.TemporaryDirectory(prefix='asl3-webui-theme-') as work:
            work=Path(work)
            for name,data in [(STYLE,CSS.replace("__ASL_AUTH_LOGO__",logo_name).encode()),(THEME_SCRIPT,THEME_JS.encode()),(logo_name,logo),('index.html',updated_html.encode())]:
                source=work/Path(name).name;source.write_bytes(data);os.chmod(source,0o644)
                atomic_copy(source,target/name)
    except Exception:
        restore(backup)
        raise
    print('ASL Web UI skin installed: matching logo, dark page surfaces and login card, charcoal navigation, gray buttons and rounded cards.')
    print('Application JavaScript, backend, authentication and node controls were not changed.')
    print('Undo ASL Web UI branding: sudo bash dashboard.sh --restore-webui '+str(backup))
    print('Package upgrades may replace these frontend files; rerun dashboard.sh to reapply the skin.')
    print('Hard-refresh ASL Web UI with Ctrl+Shift+R; no ASL Web UI or Asterisk restart is required.')
except Exception as error:
    sys.exit('ERROR: '+str(error))

ASL3_WEBUI_THEME_PY
}



# Self-contained, separate Allmon3 interface and authenticated shared favorites.
# Assets are embedded in this script. Existing Allmon3 APIs remain package-managed.
apply_allmon_interface() {
    python3 - "$DASHBOARD_LOGO_FILE" "$@" <<'ASL3_ALLMON_UI_PY'
#!/usr/bin/python3
"""Install the separate Allmon3 Favorite Launcher. Embedded by dashboard.sh.
Copyright 2026. SPDX-License-Identifier: AGPL-3.0-or-later.
"""
import argparse
import base64
import configparser
from datetime import datetime, timezone
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from urllib.request import urlopen, build_opener, ProxyHandler
import zlib

_bundle = base64.b64decode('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')
if hashlib.sha256(_bundle).hexdigest() != '42b16ddbdb9a7b13b9078258e450175d6fc38298a3774a3e8a919c8c15fda669':
    raise RuntimeError("Embedded Allmon3 source bundle checksum failed")
ASSETS = json.loads(zlib.decompress(_bundle))
UI_ROOT = "/usr/local/share/asl3-allmon3-ui"
SERVER = "/usr/local/lib/asl3-allmon3-ui/favorites_server.py"
CONF = "/etc/apache2/conf-available/00-asl3-allmon3-ui.conf"
ENABLED = "/etc/apache2/conf-enabled/00-asl3-allmon3-ui.conf"
CONFIG = "/etc/asl3-allmon3-ui.json"
UNIT = "/etc/systemd/system/asl3-allmon3-ui.service"
STATE = "/var/lib/asl3-allmon3-ui"
BACKUPS = "/var/backups/asl3-allmon3-ui"
SERVICE = "asl3-allmon3-ui.service"
BASE_ASSETS = ("index.html", "app.css", "app.js", "SOURCE.txt", "LICENSE.txt", "sources/favorites_server.py", "sources/installer.py", "logo.png")
MANAGED = tuple(UI_ROOT + "/" + name for name in BASE_ASSETS) + (SERVER, CONF, ENABLED, CONFIG, UNIT)
NO_PROXY = build_opener(ProxyHandler({}))


def wait_for_allmon_api(auth_host, auth_port, timeout=30.0, interval=0.25):
    """systemctl restart returns before Allmon3's HTTP listener is ready.

    Probe both API endpoints until they are usable. A fixed sleep either races
    on slower nodes or delays already-ready ones, so use a bounded readiness loop.
    These are read-only probes; no login or radio command is sent.
    """
    host = "[" + auth_host + "]" if ":" in auth_host else auth_host
    base = f"http://{host}:{auth_port}"
    deadline = time.monotonic() + timeout
    last_error = None
    print(f"Waiting up to {timeout:g}s for the Allmon3 API at {base}…", flush=True)
    while time.monotonic() < deadline:
        try:
            remaining = deadline - time.monotonic()
            with NO_PROXY.open(base + "/node/listall", timeout=max(0.01, min(2.0, remaining))) as response:
                result = json.loads(response.read(65536))
            if not isinstance(result, dict) or not isinstance(result.get("SUCCESS"), list):
                raise ValueError("Node list response changed")
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            with NO_PROXY.open(base + "/auth/check", timeout=max(0.01, min(2.0, remaining))) as response:
                auth = json.loads(response.read(65536))
            if not isinstance(auth, dict) or not ("SUCCESS" in auth or "SECURITY" in auth):
                raise ValueError("Login response changed")
            print("Allmon3 API is ready.", flush=True)
            return
        except (OSError, ValueError) as error:
            last_error = error
        remaining = deadline - time.monotonic()
        if remaining > 0:
            time.sleep(min(interval, remaining))
    raise RuntimeError(
        f"Allmon3 API at {base} did not become ready within {timeout:g}s. "
        "Check sudo systemctl status allmon3.service and its journal. "
        f"Last response: {last_error or 'startup deadline reached'}"
    ) from last_error


def main():
    parser = argparse.ArgumentParser(description="Allmon3 vertical interface installer")
    parser.add_argument("logo")
    parser.add_argument("--restore", metavar="BACKUP_DIRECTORY")
    parser.add_argument("--remove", action="store_true")
    parser.add_argument("--no-restart", action="store_true")
    args = parser.parse_args()
    staging = os.environ.get("DESTDIR", "")
    if staging and (not Path(staging).is_absolute() or Path(staging).resolve() == Path("/")):
        raise RuntimeError("DESTDIR must be an absolute staging directory other than /.")
    if not staging and os.geteuid() != 0:
        raise RuntimeError("Run with sudo bash dashboard.sh")
    def path(name):
        return Path(staging + name)
    def safe(name):
        target = path(name)
        limit = Path(staging) if staging else Path("/")
        for parent in target.parents:
            if parent.is_symlink():
                raise RuntimeError("Refusing symlinked installation directory: " + str(parent))
            if parent == limit:
                break
        if target.is_symlink() and name != ENABLED:
            raise RuntimeError("Refusing symlinked managed file: " + str(target))
        if target.is_dir():
            raise RuntimeError("Expected file, found directory: " + str(target))
        return target
    def run(argv, check=True):
        return subprocess.run(argv, check=check, text=True, capture_output=True)
    def active():
        return not staging and run(["systemctl", "is-active", "--quiet", SERVICE], False).returncode == 0
    def is_enabled():
        return not staging and run(["systemctl", "is-enabled", "--quiet", SERVICE], False).returncode == 0
    def atomic(destination, data, mode=0o644):
        destination.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
        fd, temp = tempfile.mkstemp(prefix=".asl3-ui-", dir=destination.parent)
        try:
            with os.fdopen(fd, "wb") as handle:
                handle.write(data)
                handle.flush()
                os.fsync(handle.fileno())
            os.chmod(temp, mode)
            os.replace(temp, destination)
        finally:
            if os.path.lexists(temp):
                os.unlink(temp)
    def backup():
        stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S.%fZ")
        directory = path(BACKUPS) / (stamp + "-" + str(os.getpid()))
        directory.mkdir(parents=True, mode=0o700)
        manifest = {"format": 1, "files": {}, "service_active": active(), "service_enabled": is_enabled()}
        for name in MANAGED:
            target = safe(name)
            if target.is_symlink():
                manifest["files"][name] = {"kind": "symlink", "target": os.readlink(target)}
            elif target.exists():
                saved = directory / "files" / name.lstrip("/")
                saved.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(target, saved)
                manifest["files"][name] = {"kind": "file", "mode": target.stat().st_mode & 0o777, "sha256": hashlib.sha256(target.read_bytes()).hexdigest()}
            else:
                manifest["files"][name] = {"kind": "absent"}
        # Data backups are independent of interface rollback: never overwrite live favorites.
        state = path(STATE) / "favorites.json"
        if state.exists():
            if state.is_symlink():
                raise RuntimeError("Favorites file is a symlink; review it first.")
            shutil.copy2(state, directory / "favorites.json.saved")
        atomic(directory / "manifest.json", (json.dumps(manifest, indent=2) + "\n").encode(), 0o600)
        return directory, manifest
    def read_backup(directory):
        if directory.is_symlink():
            raise RuntimeError("Backup directory must not be a symlink.")
        manifest = json.loads((directory / "manifest.json").read_text())
        if manifest.get("format") != 1 or set(manifest.get("files", {})) != set(MANAGED):
            raise RuntimeError("Unrecognized interface backup manifest.")
        for name, item in manifest["files"].items():
            safe(name)
            if item["kind"] == "file":
                source = directory / "files" / name.lstrip("/")
                if source.is_symlink() or not source.is_file() or hashlib.sha256(source.read_bytes()).hexdigest() != item["sha256"]:
                    raise RuntimeError("Missing or changed backup file: " + name)
            elif item["kind"] == "symlink":
                if name != ENABLED or item["target"] != "../conf-available/00-asl3-allmon3-ui.conf":
                    raise RuntimeError("Unexpected backup symlink.")
            elif item["kind"] != "absent":
                raise RuntimeError("Invalid backup file type.")
        return manifest
    def restore_files(directory, manifest):
        for name, item in manifest["files"].items():
            target = safe(name)
            if item["kind"] == "file":
                source = directory / "files" / name.lstrip("/")
                atomic(target, source.read_bytes(), item["mode"])
            elif item["kind"] == "symlink":
                target.parent.mkdir(parents=True, exist_ok=True)
                if target.exists() or target.is_symlink(): target.unlink()
                target.symlink_to(item["target"])
            elif target.exists() or target.is_symlink(): target.unlink()
    def validate_apache():
        result = run(["apache2ctl", "configtest"], False)
        if result.returncode:
            raise RuntimeError("Apache configuration check failed: " + result.stderr.strip())
    def sync_services(manifest=None):
        if staging:
            return
        run(["systemctl", "daemon-reload"])
        enabled = manifest["service_enabled"] if manifest else True
        running = manifest["service_active"] if manifest else True
        run(["systemctl", "enable" if enabled else "disable", SERVICE], check=False)
        if args.no_restart:
            if manifest:
                print("Activation deferred. Reload Apache after checking its configuration; restart or stop asl3-allmon3-ui.service to match the restored configuration.")
            else:
                print("Activation deferred. Run: sudo systemctl daemon-reload; sudo systemctl enable --now asl3-allmon3-ui.service; sudo systemctl restart asl3-allmon3-ui.service; sudo apache2ctl configtest; sudo systemctl reload apache2")
            return
        if running:
            run(["systemctl", "restart", SERVICE])
            if not active(): raise RuntimeError("Favorites service failed to start.")
        else:
            run(["systemctl", "stop", SERVICE], False)
        validate_apache()
        run(["systemctl", "reload", "apache2.service"])

    if args.restore:
        directory = Path(args.restore).absolute()
        manifest = read_backup(directory)
        safety, safety_manifest = backup()
        try:
            restore_files(directory, manifest)
            if not staging: validate_apache()
            sync_services(manifest)
        except Exception:
            restore_files(safety, safety_manifest)
            if not staging and not args.no_restart: sync_services(safety_manifest)
            raise
        print("Allmon3 interface restored. Shared favorites were preserved. Safety backup:", safety)
        return

    if args.remove:
        directory, manifest = backup()
        enabled = safe(ENABLED)
        if enabled.exists() or enabled.is_symlink(): enabled.unlink()
        try:
            if not staging:
                validate_apache()
                if not args.no_restart:
                    run(["systemctl", "reload", "apache2.service"])
                    run(["systemctl", "disable", "--now", SERVICE], False)
            print("Custom interface disabled; /allmon3/ returns to the original screen. Favorites preserved.")
            print("Interface backup:", directory)
            if args.no_restart: print("Run sudo systemctl reload apache2 and sudo systemctl disable --now asl3-allmon3-ui.service to activate removal.")
        except Exception:
            restore_files(directory, manifest)
            raise
        return

    if not path("/etc/apache2/conf-available").is_dir():
        raise RuntimeError("This interface installer requires Apache2 with the standard Debian conf-available directory.")
    if not path("/etc/apache2/conf-enabled/allmon3.conf").exists():
        raise RuntimeError("Enable the packaged Allmon3 Apache configuration first: sudo a2enconf allmon3")
    if not staging and not all(shutil.which(name) for name in ("apache2ctl", "systemctl", "dpkg-query")):
        raise RuntimeError("Apache2, systemd and the Allmon3 package are required.")
    root = path("/usr/share/allmon3")
    for file, tokens in {"js/index.js": ("new WebSocket", "node.CONNS"), "js/commands.js": ("master/cmd", "ilink"), "index.html": ("header-banner-img",)}.items():
        source = (root / file).read_text()
        if not all(token in source for token in tokens):
            raise RuntimeError("Unrecognized Allmon3 API/frontend contract: " + file + ". Original Allmon3 was left available.")
    if not staging:
        version = run(["dpkg-query", "-W", "-f=${Version}", "allmon3"]).stdout.strip()
        print("Allmon3 package:", version, "(source compatibility checked against 1.11-1.deb13)")
    cfg = configparser.ConfigParser(interpolation=None, inline_comment_prefixes=(";", "#"))
    cfg.read(path("/etc/allmon3/web.ini"))
    if not cfg.has_section("web"): raise RuntimeError("Missing [web] in Allmon3 web.ini")
    auth_port = cfg.getint("web", "HTTP_PORT", fallback=16080)
    bind = cfg.get("web", "WS_BIND_ADDR", fallback="").strip().strip('"\'')
    auth_host = {"": "127.0.0.1", "0.0.0.0": "127.0.0.1", "::": "::1"}.get(bind, bind)
    ipaddress.ip_address(auth_host)
    if not 1 <= auth_port <= 65535: raise RuntimeError("Invalid Allmon3 HTTP_PORT")
    port = 16890
    if path(CONFIG).exists():
        current = json.loads(path(CONFIG).read_text())
        port = int(current["port"])
    if not 1024 <= port <= 65535 or port == auth_port: raise RuntimeError("Invalid or conflicting favorites service port")
    if not staging:
        wait_for_allmon_api(auth_host, auth_port)
        # Refuse to take over a port belonging to an unrelated local service.
        try:
            with NO_PROXY.open(f"http://127.0.0.1:{port}/health", timeout=2) as response:
                if json.loads(response.read(1024)).get("service") != "asl3-allmon3-ui":
                    raise RuntimeError("Favorites port is occupied by another service")
        except OSError:
            with socket.socket() as sock:
                try: sock.bind(("127.0.0.1", port))
                except OSError as error: raise RuntimeError("Favorites port is occupied: " + str(port)) from error
    logo = Path(args.logo).read_bytes()
    if not logo.startswith(b"\x89PNG\r\n\x1a\n"): raise RuntimeError("Invalid logo PNG")
    payload = {UI_ROOT + "/" + name: value.encode() for name, value in ASSETS.items() if name in BASE_ASSETS}
    payload[UI_ROOT + "/logo.png"] = logo
    payload[SERVER] = ASSETS["sources/favorites_server.py"].encode()
    payload[CONFIG] = (json.dumps({"port": port, "auth_host": auth_host, "auth_port": auth_port}, indent=2) + "\n").encode()
    payload[UNIT] = b'''[Unit]
Description=Shared favorites for the ASL3 Allmon3 interface
After=network.target allmon3.service

[Service]
Type=simple
DynamicUser=yes
StateDirectory=asl3-allmon3-ui
StateDirectoryMode=0700
ExecStart=/usr/bin/python3 /usr/local/lib/asl3-allmon3-ui/favorites_server.py
Restart=on-failure
RestartSec=3
UMask=0077
NoNewPrivileges=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectSystem=strict
ProtectHome=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX

[Install]
WantedBy=multi-user.target
'''
    payload[CONF] = f'''# ASL3 vertical Allmon3 interface. Managed by dashboard.sh.
# Package files and Allmon3's command/status proxy remain untouched.
Alias "/allmon3-ui/" "{UI_ROOT}/"
<Directory "{UI_ROOT}">
    Require all granted
    AllowOverride None
    Options -Indexes -ExecCGI -Includes
    DirectoryIndex index.html
    <IfModule mod_headers.c>
        Header set Cache-Control "no-cache"
        Header set X-Content-Type-Options "nosniff"
        Header set Referrer-Policy "same-origin"
        Header set Content-Security-Policy "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self'; connect-src 'self'; object-src 'none'; base-uri 'self'; frame-ancestors 'self'"
    </IfModule>
</Directory>
<Directory "{UI_ROOT}/sources">
    ForceType text/plain
</Directory>
ProxyPass "/allmon3-ui-api/" "http://127.0.0.1:{port}/" retry=0 timeout=10
<Location "/allmon3-ui-api/">
    ProxyPreserveHost On
    <IfModule mod_headers.c>
        Header set Cache-Control "no-store"
    </IfModule>
</Location>
# Existing bookmarks and the dashboard's Node Links open the new interface.
# index.html and voter.html remain directly accessible as the original UI.
RedirectMatch 302 "^/allmon3/?$" "/allmon3-ui/"
RedirectMatch 302 "^/allmon3-ui$" "/allmon3-ui/"
'''.encode()
    for name in MANAGED: safe(name)
    existing_link = path(ENABLED)
    if existing_link.is_symlink() and os.readlink(existing_link) != "../conf-available/00-asl3-allmon3-ui.conf":
        raise RuntimeError("Unexpected enabled Apache configuration link; review it first.")
    if not staging:
        # Allmon3 already requires these modules; do not silently install or change webservers.
        modules = run(["apache2ctl", "-M"]).stdout
        if not all(name in modules for name in ("alias_module", "proxy_module", "proxy_http_module")):
            raise RuntimeError("Apache alias, proxy and proxy_http modules must be enabled first.")
        validate_apache()
    directory, manifest = backup()
    print("Interface backup:", directory)
    try:
        for name, data in payload.items(): atomic(safe(name), data)
        existing_link.parent.mkdir(parents=True, exist_ok=True)
        if existing_link.exists() or existing_link.is_symlink(): existing_link.unlink()
        existing_link.symlink_to("../conf-available/00-asl3-allmon3-ui.conf")
        if not staging: validate_apache()
        sync_services()
        if not staging and not args.no_restart:
            for attempt in range(20):
                try:
                    with NO_PROXY.open(f"http://127.0.0.1:{port}/health", timeout=1) as response:
                        if json.loads(response.read(1024)).get("service") != "asl3-allmon3-ui": raise RuntimeError("Favorites service health check failed")
                    break
                except OSError:
                    if attempt == 19: raise RuntimeError("Favorites service failed its health check")
                    time.sleep(0.15)
    except Exception:
        restore_files(directory, manifest)
        if not staging and not args.no_restart:
            try:
                run(["systemctl", "stop", SERVICE], False)
                run(["systemctl", "daemon-reload"], False)
                if manifest["service_active"]: run(["systemctl", "restart", SERVICE], False)
                if not manifest["service_enabled"]: run(["systemctl", "disable", SERVICE], False)
                run(["systemctl", "reload", "apache2.service"], False)
            except Exception: pass
        raise
    print("Vertical Allmon3 interface installed: /allmon3-ui/ (also opens from /allmon3/).")
    print("Shared favorites:", STATE + "/favorites.json", "— preserved across script reruns and interface restores.")
    print("Original interface: /allmon3/index.html ; voter: /allmon3/voter.html")
    print("Reapply after updates: sudo bash dashboard.sh --allmon-only")
    print("Undo this interface: sudo bash dashboard.sh --restore-allmon-ui " + str(directory))
    print("Disable this interface: sudo bash dashboard.sh --remove-allmon-ui")


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        sys.exit("ERROR installing Allmon3 interface: " + str(error))

ASL3_ALLMON_UI_PY
}

apply_allmon_branding() {
    python3 - "$DASHBOARD_LOGO_FILE" "$@" <<'ASL3_ALLMON_THEME_PY'
import argparse, json, os
from datetime import datetime, timezone
from pathlib import Path
import re, shutil, subprocess, sys, tempfile

CSS = '/* Match the ASL3 dashboard\'s chrome without changing radio/status colors. */\n:root {\n  --am3-navbar-background: #252527;\n  --am3-navbar-color: #f5f5f7;\n  --am3-nodetitle-background: #343438;\n  --am3-nodetitle-color: #f5f5f7;\n  --am3-nodetitle-button-hl: #5f6368;\n  --am3-conntable-header-text: #f5f5f7;\n  --am3-conntable-header-bg: #343438;\n  --am3-conntable-border-color: #48484d;\n  --bs-body-bg: #252527;\n  --bs-body-color: #f5f5f7;\n  --bs-border-color: #48484d;\n}\nbody {\n  background-color: #252527;\n  color: #f5f5f7;\n  font-family: system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;\n}\n.sidebar.bg-light { background-color: #2e2e31 !important; color: #f5f5f7; }\n.sidebar-sticky { border-inline-end: 1px solid #48484d; }\n.sidebar-sticky img[src$="asl-sidebar-logo.png"] { max-width: 84px; height: auto; }\n.navbar .navbar-brand { padding-block: 4px; }\n.header-banner-img { height: 40px; max-height: 40px; width: auto; }\n.nodeline-header { border-radius: 12px !important; }\n#asl-statmon-dashboard-area .table {\n  --bs-table-color: #f5f5f7;\n  --bs-table-bg: #2e2e31;\n  --bs-table-border-color: #48484d;\n  --bs-table-hover-bg: #414146;\n  --bs-table-hover-color: #ffffff;\n}\n.btn-secondary {\n  --bs-btn-color: #ffffff;\n  --bs-btn-bg: #6f7378;\n  --bs-btn-border-color: #6f7378;\n  --bs-btn-hover-color: #ffffff;\n  --bs-btn-hover-bg: #5f6368;\n  --bs-btn-hover-border-color: #5f6368;\n  --bs-btn-active-color: #ffffff;\n  --bs-btn-active-bg: #505459;\n  --bs-btn-active-border-color: #505459;\n  border-radius: 10px;\n}\n.btn-outline-dark {\n  --bs-btn-color: #f5f5f7;\n  --bs-btn-border-color: #c4c4cb;\n  --bs-btn-hover-color: #ffffff;\n  --bs-btn-hover-bg: #5f6368;\n  --bs-btn-hover-border-color: #c4c4cb;\n}\n.modal-content {\n  --bs-modal-color: #f5f5f7;\n  --bs-modal-bg: #2e2e31;\n  --bs-modal-border-color: #48484d;\n  --bs-modal-header-border-color: #48484d;\n  --bs-modal-footer-border-color: #48484d;\n  border-radius: 16px;\n}\n.modal-content .btn-close { filter: invert(1) grayscale(100%); }\n.modal-content input:not([type="hidden"]):not([type="checkbox"]):not([type="radio"]) {\n  background-color: #252527; color: #f5f5f7; border: 1px solid #64646b; border-radius: 6px;\n}\nfooter a { color: #c4c4cb; }\nfooter a:hover { color: #ffffff; }\n/* am3-tx-*, am3-no-tx, node-conn-keyed, node-conn-noconn and voter\n * signal colors deliberately retain their existing settings. */\n\n/* Keep tooltip labels readable above both dark and status-colored rows. */\n.tooltip, .nodeline-tooltip {\n  --bs-tooltip-bg: #151515;\n  --bs-tooltip-color: #ffffff;\n}\n.tooltip .tooltip-inner {\n  background-color: #151515;\n  color: #ffffff;\n}\n\n:root{--asl-auth-logo:url("../img/dashboard-logo.png")}\n/* ASL3 shared login design. Same source embedded locally on every app origin.\n * Presentation only: native authentication, alerts, OTP and password managers\n * remain owned by Cockpit, ASL Web UI and Allmon3 respectively. */\n:root {\n  --asl-auth-bg:#252527; --asl-auth-panel:#2e2e31; --asl-auth-border:#48484d;\n  --asl-auth-text:#f5f5f7; --asl-auth-muted:#c4c4cb;\n  --asl-auth-button:#6f7378; --asl-auth-hover:#5f6368;\n  --asl-auth-width:460px; --asl-auth-radius:16px; --asl-auth-control-radius:10px;\n  --asl-auth-padding:24px; --asl-auth-logo-size:64px;\n  --asl-auth-font:system-ui,-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;\n}\n/* The existing dashboard and app headers are the visual reference. */\n.dashboard-header{grid-template-columns:var(--asl-auth-logo-size) minmax(0,1fr);gap:16px}\n.dashboard-header .brand-logo{width:var(--asl-auth-logo-size);height:var(--asl-auth-logo-size)}\n.dashboard-header .brand-copy h1{font:750 20px/1.25 var(--asl-auth-font);letter-spacing:-.02em}\n.dashboard-header .brand-copy p{font:400 16px/1.4 var(--asl-auth-font);color:var(--asl-auth-muted)}\n\n/* Full-page login surfaces; a long PAM/OTP conversation remains scrollable. */\nbody.login-pf {\n  --content-width:var(--asl-auth-width); --gap:0px;\n  display:grid; grid-template-areas:". banner ." ". login ." ". details ." ". recent .";\n  grid-template-columns:minmax(16px,1fr) minmax(0,var(--asl-auth-width)) minmax(16px,1fr);\n  grid-template-rows:repeat(4,auto); align-content:center; column-gap:0; row-gap:12px;\n  min-block-size:100vh; min-block-size:100dvh; padding-block:32px;\n  background:var(--asl-auth-bg)!important; color:var(--asl-auth-text);\n  font:400 18px/1.45 var(--asl-auth-font); color-scheme:dark;\n}\nbody.login-pf #badge{display:none} /* Same logo is placed inside the card below. */\n.asl-login {\n  display:flex; flex-direction:column; align-items:center; justify-content:center;\n  min-height:100vh; min-height:100dvh; padding:32px 16px; gap:16px;\n  background:var(--asl-auth-bg)!important; color:var(--asl-auth-text);\n  font:400 18px/1.45 var(--asl-auth-font);\n}\n.asl-login>.asl-login-logo{display:none} /* Repeated in the card\'s brand header. */\n\n/* One card geometry on all login screens, including the Allmon3 popup. */\nbody.login-pf #main, body.login-pf #recent-hosts,\n.asl-login-card, #login-panel.login-dialog, #login-modal-content {\n  box-sizing:border-box; width:100%; max-width:var(--asl-auth-width);\n  padding:var(--asl-auth-padding); border:1px solid var(--asl-auth-border);\n  border-radius:var(--asl-auth-radius); background:var(--asl-auth-panel);\n  color:var(--asl-auth-text); box-shadow:0 12px 36px rgb(0 0 0 / 20%);\n  font:400 18px/1.45 var(--asl-auth-font); text-align:left;\n}\nbody.login-pf #main{inline-size:100%;margin:0}\nbody.login-pf #recent-hosts{margin:0}\nbody.login-pf #login-details{inline-size:100%;padding:16px 24px;margin:0;border:1px solid var(--asl-auth-border);border-radius:16px;background:var(--asl-auth-panel);color:var(--asl-auth-muted)}\n.asl-login-card{display:grid;gap:20px}\n#login-panel.login-dialog{width:min(calc(100vw - 32px),var(--asl-auth-width));margin:auto!important;max-height:calc(100dvh - 32px)}\n#login-panel::backdrop{background:rgb(0 0 0 / 60%)}\n\n/* Brand block: a 64px local logo, one identity and an app-specific subtitle. */\nbody.login-pf #brand, .asl-login-card .asl-brand, .asl-auth-brand {\n  box-sizing:border-box;min-height:64px;margin:0 0 20px;padding:0 0 0 80px;\n  background-image:var(--asl-auth-logo);background-repeat:no-repeat;\n  background-position:left center;background-size:64px auto;\n  display:flex;flex-direction:column;justify-content:center;gap:4px;\n  text-align:left;text-transform:none;letter-spacing:-.02em;\n}\nbody.login-pf #brand{font-size:0;line-height:0}\nbody.login-pf #brand::before, .asl-login-card .asl-brand>div::before, .asl-auth-brand strong {\n  content:"AllStarLink 3 | Debian 13";display:block;\n  font:750 20px/1.25 var(--asl-auth-font);color:var(--asl-auth-text);letter-spacing:-.02em;\n}\nbody.login-pf #brand::after{\n  content:"Cockpit · Linux administration";display:block;margin:0;\n  font:400 16px/1.4 var(--asl-auth-font);color:var(--asl-auth-muted);letter-spacing:normal;\n}\n.asl-login-card .asl-brand{margin:0}\n.asl-login-card .asl-brand b{display:none}\n.asl-login-card .asl-brand span,.asl-auth-brand span{\n  display:block;font:400 16px/1.4 var(--asl-auth-font);color:var(--asl-auth-muted);letter-spacing:normal;\n}\n.asl-auth-brand{padding-left:0;flex-direction:row;align-items:center;justify-content:flex-start;gap:16px}\n.asl-auth-brand img{display:block;flex:0 0 64px;width:64px;height:64px;object-fit:contain;background:transparent}\n.asl-auth-brand>div{min-width:0}\n.asl-auth-brand strong{content:normal}\n\n/* Readable labels and identical fields, including the native OTP inputs. */\n:is(body.login-pf #main,.asl-login-card,#login-panel,#login-modal-content) label {\n  color:var(--asl-auth-text);font:550 18px/1.4 var(--asl-auth-font);\n}\n:is(body.login-pf #main,.asl-login-card,#login-panel,#login-modal-content) input:not([type=checkbox]):not([type=radio]):not([type=hidden]),\n:is(body.login-pf #main,.asl-login-card,#login-panel,#login-modal-content) select {\n  box-sizing:border-box;width:100%;max-width:100%;min-height:48px;padding:10px 12px;\n  font:400 18px/1.3 var(--asl-auth-font);background:var(--asl-auth-bg);color:var(--asl-auth-text);\n  border:1px solid #727279;border-radius:var(--asl-auth-control-radius);box-shadow:none;\n}\nbody.login-pf #main .control-label{display:block;min-block-size:0;padding:0;margin:0 0 6px;white-space:normal}\nbody.login-pf #main .form-group{margin:0 0 16px}\n.asl-login-card .pf-v6-c-form{gap:16px}\n.asl-login-card .pf-v6-c-form__label{padding-bottom:6px}\n#login-panel label{display:block;margin:16px 0 6px}\n#login-panel :is(.dialog-title h2),#login-modal-content .modal-title {\n  font:700 20px/1.3 var(--asl-auth-font);letter-spacing:normal;margin:0;\n}\n#login-panel .dialog-title{margin-bottom:4px}\n#login-panel>p{font-size:16px;color:var(--asl-auth-muted);margin:8px 0 0}\n\n/* Full-width primary action and matching secondary controls. */\nbody.login-pf #login-button, body.login-pf #login-again,\n.asl-login-card .pf-v6-c-button.pf-m-primary,\n#login-panel button[type=submit], #login-modal-content button[type=submit] {\n  --pf-v6-c-button--m-primary--BackgroundColor:var(--asl-auth-button);\n  --pf-v6-c-button--m-primary--Color:#fff;\n  box-sizing:border-box;width:100%;min-height:48px;block-size:auto;\n  padding:10px 14px;border:1px solid #858990;border-radius:10px;\n  background:var(--asl-auth-button);color:#fff;\n  font:650 18px/1.3 var(--asl-auth-font);box-shadow:none;\n}\nbody.login-pf #login-button:hover:enabled,.asl-login-card .pf-v6-c-button.pf-m-primary:hover:enabled,\n#login-panel button[type=submit]:hover:enabled,#login-modal-content button[type=submit]:hover:enabled{background:var(--asl-auth-hover)}\nbody.login-pf #main .login-actions{display:flex;flex-direction:column;gap:12px;align-items:stretch;padding-top:4px;margin:0}\nbody.login-pf #login-button{flex-basis:auto}\n#login-panel .actions{display:grid;grid-template-columns:1fr;gap:12px;margin-top:16px}\n#login-panel #login-cancel{font:650 18px/1.3 var(--asl-auth-font);padding:10px 14px;min-height:48px;background:transparent;border:1px solid var(--asl-auth-muted);color:var(--asl-auth-text);border-radius:10px}\nbody.login-pf #login-password-toggle{min-width:48px;min-height:48px;border:1px solid #727279;border-radius:10px;background:var(--asl-auth-bg);color:var(--asl-auth-text)}\n:is(body.login-pf #main,.asl-login-card,#login-panel,#login-modal-content) :is(input,select,button,a):focus-visible{outline:3px solid var(--asl-auth-text);outline-offset:3px}\n:is(body.login-pf #main,.asl-login-card,#login-panel,#login-modal-content) button:disabled{opacity:.6}\n.asl-login-foot{font:400 16px/1.45 var(--asl-auth-font);color:var(--asl-auth-muted);width:100%;max-width:460px;margin:0;text-align:center}\n\n/* Match stock Allmon3\'s login dialog without changing its form or callbacks. */\n#loginModal .modal-dialog{width:100%;max-width:492px;padding:16px;margin:0 auto;min-height:100%;display:flex;align-items:center}\n#loginModal #loginBox{width:100%;min-width:0}\n#login-modal-content .modal-header{padding:0 0 12px;border:0}\n#login-modal-content .modal-body{padding:0}\n#login-modal-content .modal-footer{padding:16px 0 0;border:0;display:grid;grid-template-columns:1fr;gap:12px}\n#login-modal-content .modal-footer>*{margin:0;width:100%;min-height:48px;border-radius:10px;font:650 18px/1.3 var(--asl-auth-font)}\n#login-modal-content .row{display:flex;flex-direction:column;align-items:stretch!important;margin:0 0 16px;gap:6px}\n#login-modal-content :is(.col-4,.col-6){width:100%;max-width:100%;padding:0;text-align:left!important}\n#login-modal-content br{display:none}\n@media(max-width:479px){\n  :root{--asl-auth-padding:20px}\n  body.login-pf{padding-block:16px}\n  .asl-login{padding-block:16px}\n}\n'
LOGO_FILE = sys.argv.pop(1)
FILES = ('/etc/allmon3/custom.css','/etc/allmon3/web.ini',
         '/usr/share/allmon3/img/dashboard-logo.png','/usr/share/allmon3/img/asl-sidebar-logo.png',
         '/usr/share/allmon3/index.html','/usr/share/allmon3/voter.html')
LEGACY_FILES = set(FILES[:4])
START = '/* ASL3 dashboard skin: begin */'
END = '/* ASL3 dashboard skin: end */'
parser = argparse.ArgumentParser(description='Apply matching Allmon3 branding using its custom CSS and logo settings.')
parser.add_argument('--restore',metavar='BACKUP_DIRECTORY')
parser.add_argument('--no-restart',action='store_true')
args = parser.parse_args()
staging = os.environ.get('DESTDIR','')
if staging and (not Path(staging).is_absolute() or Path(staging).resolve()==Path('/')):
    sys.exit('DESTDIR must be an absolute staging directory other than /.')
if not staging and os.geteuid()!=0:sys.exit('Run from SSH with: sudo bash dashboard.sh')
def path(name):return Path(staging+name)

def atomic_copy(source,destination):
    temp=destination.parent/('.asl3-theme-'+str(os.getpid())+'-'+destination.name)
    try:
        shutil.copy2(source,temp,follow_symlinks=False)
        if os.geteuid()==0:
            stat=source.lstat();os.chown(temp,stat.st_uid,stat.st_gid,follow_symlinks=False)
        os.replace(temp,destination)
    finally:
        if temp.exists() or temp.is_symlink():temp.unlink()

def remove_icon_links(html):
    def keep(match):
        rel = re.search(r"\brel\s*=\s*([\"'])(.*?)\1", match.group(), flags=re.I)
        tokens = rel.group(2).lower().split() if rel else []
        return '' if any(t in ('icon','apple-touch-icon','apple-touch-icon-precomposed') for t in tokens) else match.group()
    return re.sub(r'<link\b[^>]*>', keep, html, flags=re.I)

def restore(backup):
    manifest=json.loads((backup/'manifest.json').read_text())
    saved = manifest.get('files',{})
    if not isinstance(saved,dict) or not LEGACY_FILES.issubset(saved) or not set(saved).issubset(FILES):raise RuntimeError('Invalid Allmon3 backup manifest.')
    for name,present in manifest['files'].items():
        if path(name).parent.is_symlink():raise RuntimeError('Restore directory is a symlink: '+str(path(name).parent))
        source=backup/'originals'/name.lstrip('/')
        if present and not (source.exists() or source.is_symlink()):raise RuntimeError('Missing backup original: '+name)
    for name,present in manifest['files'].items():
        destination=path(name)
        if present:atomic_copy(backup/'originals'/name.lstrip('/'),destination)
        elif destination.exists() or destination.is_symlink():destination.unlink()

def reload_service():
    if staging or args.no_restart:
        print('Allmon3 was not restarted. Apply the logo setting later: sudo systemctl try-restart allmon3.service')
    elif shutil.which('systemctl'):
        active=subprocess.run(['systemctl','is-active','--quiet','allmon3.service']).returncode==0
        if active:
            result=subprocess.run(['systemctl','try-restart','allmon3.service'])
            if result.returncode:print('Branding saved, but Allmon3 restart failed. Check systemctl status allmon3.service.',file=sys.stderr)
            else:print('Allmon3 restarted; users may need to log in again. Asterisk was not restarted.')
        else:print('Allmon3 is inactive; its next start will read the logo setting.')
    else:print('Restart Allmon3 separately to load the logo setting.')

try:
    if args.restore:
        restore(Path(args.restore).resolve());print('Previous Allmon3 branding restored.');reload_service();sys.exit(0)
    root=path('/usr/share/allmon3')
    if root.is_symlink() or (root/'img').is_symlink():raise RuntimeError('Allmon3 frontend or image directory is a symlink; review it first.')
    for name in FILES[:2]:
        if path(name).is_symlink():raise RuntimeError('Allmon3 config file is a symlink; review it first: '+name)
    html=(root/'index.html').read_text()
    if not all(token in html for token in ('header-banner-img','sidebarMenu','css/custom.css')):
        raise RuntimeError('Unrecognized Allmon3 frontend layout. No Allmon3 branding was changed.')
    page_writes = {}
    for name in FILES[4:]:
        current = path(name)
        if not current.exists():continue
        if current.is_symlink():raise RuntimeError('Allmon3 page is a symlink; review it first: '+name)
        page = current.read_text()
        if len(re.findall(r'</head\s*>',page,flags=re.I))!=1:
            raise RuntimeError('Expected one head in Allmon3 page: '+name)
        page = remove_icon_links(page)
        def brand_header(match):
            tag = match.group()
            return re.sub(r"\bsrc\s*=\s*([\"'])(.*?)\1", lambda src: 'src="img/dashboard-logo.png?v=dashboard-6"', tag, count=1, flags=re.I)
        page = re.sub(r"<img\b[^>]*\bid\s*=\s*([\"'])header-banner-img\1[^>]*>", brand_header, page, flags=re.I)
        login_brand_start = '<!-- ASL3 unified login brand: begin -->'
        login_brand_end = '<!-- ASL3 unified login brand: end -->'
        if page.count(login_brand_start) != page.count(login_brand_end) or page.count(login_brand_start) > 1:
            raise RuntimeError('Incomplete Allmon3 login-brand markers.')
        page = re.sub(re.escape(login_brand_start)+r'.*?'+re.escape(login_brand_end), '', page, flags=re.S)
        login_brand = login_brand_start + '<div class="asl-auth-brand"><img src="img/dashboard-logo.png" width="64" height="64" alt=""><div><strong>AllStarLink 3 | Debian 13</strong><span>Allmon3 · Node links</span></div></div>' + login_brand_end
        page = re.sub(r"(<div\b[^>]*\bid\s*=\s*([\"'])login-modal-content\2[^>]*>)", lambda m:m.group()+login_brand, page, count=1, flags=re.I)
        label = 'Allmon3 Voter' if current.name=='voter.html' else 'Allmon3'
        page = re.sub(r'<title\b[^>]*>.*?</title\s*>', '<title>AllStarLink 3 | Debian 13 · '+label+'</title>', page, count=1, flags=re.I|re.S)
        icons = '<link rel="icon" type="image/png" href="img/dashboard-logo.png?v=dashboard-4">\n<link rel="apple-touch-icon" href="img/dashboard-logo.png?v=dashboard-4">\n'
        page_writes[name] = re.sub(r'</head\s*>',lambda m:icons+m.group(),page,count=1,flags=re.I).encode()
    link=root/'css/custom.css' 
    if not link.is_symlink():raise RuntimeError('Expected the packaged Allmon3 css/custom.css link to /etc/allmon3/custom.css.')
    value=Path(os.readlink(link))
    resolved=path(str(value)).resolve() if value.is_absolute() else (link.parent/value).resolve()
    if resolved!=path('/etc/allmon3/custom.css').resolve():raise RuntimeError('Unexpected Allmon3 custom.css link target.')
    original_css=path(FILES[0]).read_bytes().decode('utf-8') if path(FILES[0]).exists() else ''
    if original_css.count(START)!=original_css.count(END) or original_css.count(START)>1:
        raise RuntimeError('Existing Allmon3 skin markers are incomplete; no changes made.')
    clean=re.sub(re.escape(START)+r'.*?'+re.escape(END), '',original_css,flags=re.S)
    updated_css=clean.rstrip()+'\n\n'+START+'\n'+CSS+'\n'+END+'\n'
    original_ini=path(FILES[1]).read_bytes().decode('utf-8')
    headers=list(re.finditer(r'(?m)^[ \t]*\[([^\]\r\n]+)\][^\r\n]*(?:\r?\n|$)',original_ini))
    sections=[(i,m) for i,m in enumerate(headers) if m.group(1).strip().lower()=='web']
    if len(sections)!=1:raise RuntimeError('Expected one [web] section in Allmon3 web.ini.')
    i,section=sections[0];start=section.end();end=headers[i+1].start() if i+1<len(headers) else len(original_ini)
    body=original_ini[start:end]
    key=re.compile(r'(?mi)^([ \t]*CONFIG_HEADER_LOGO[ \t]*[=:][ \t]*)([^\r\n]*)(\r?\n|$)')
    matches=list(key.finditer(body))
    if len(matches)>1:raise RuntimeError('Duplicate CONFIG_HEADER_LOGO settings; no Allmon3 changes made.')
    if matches:
        def replacement(m):
            comment=re.search(r'([ \t]+[;#].*)$',m.group(2))
            return m.group(1)+'dashboard-logo.png'+(comment.group(1) if comment else '')+m.group(3)
        updated_body=key.sub(replacement,body,count=1)
    else:
        newline='\r\n' if '\r\n' in original_ini else '\n'
        updated_body='CONFIG_HEADER_LOGO = dashboard-logo.png'+newline+body
    updated_ini=original_ini[:start]+updated_body+original_ini[end:]
    logo=Path(LOGO_FILE).read_bytes()
    if not logo.startswith(b'\x89PNG\r\n\x1a\n'):raise RuntimeError('Downloaded dashboard logo failed validation.')
    backup_root=path('/var/backups/asl3-allmon3-theme');backup_root.mkdir(mode=0o700,parents=True,exist_ok=True)
    backup=backup_root/(datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ')+'-'+str(os.getpid()))
    backup.mkdir(mode=0o700);(backup/'originals').mkdir(mode=0o700)
    manifest={'files':{}}
    for name in FILES:
        current=path(name)
        if current.is_dir():raise RuntimeError('Expected an Allmon3 file: '+name)
        present=current.exists() or current.is_symlink();manifest['files'][name]=present
        if present:
            dest=backup/'originals'/name.lstrip('/');dest.parent.mkdir(parents=True,exist_ok=True)
            shutil.copy2(current,dest,follow_symlinks=False)
            if os.geteuid()==0:
                stat=current.lstat();os.chown(dest,stat.st_uid,stat.st_gid,follow_symlinks=False)
    (backup/'manifest.json').write_text(json.dumps(manifest,indent=2)+'\n')
    print('Allmon3 backup:',backup)
    try:
        with tempfile.TemporaryDirectory(prefix='asl3-allmon-theme-') as directory:
            work=Path(directory)
            writes = dict(zip(FILES[:4],(updated_css.encode(),updated_ini.encode(),logo,logo)))
            writes.update(page_writes)
            for name,data in writes.items():
                source=work/Path(name).name;source.write_bytes(data)
                current=path(name)
                if current.exists() and not current.is_symlink():
                    stat=current.stat();os.chmod(source,stat.st_mode & 0o7777)
                    if os.geteuid()==0:os.chown(source,stat.st_uid,stat.st_gid)
                else:os.chmod(source,0o644)
                atomic_copy(source,current)
    except Exception:
        restore(backup);raise
    print('Allmon3 skin installed using its custom stylesheet and header-logo setting.')
    print('Existing custom CSS retained; transmit, receive, connection and voter status colors preserved.')
    print('Undo Allmon3 branding: sudo bash dashboard.sh --restore-allmon '+str(backup))
    reload_service()
    print('Hard-refresh Allmon3 with Ctrl+Shift+R.')
except Exception as error:sys.exit('ERROR: '+str(error))

ASL3_ALLMON_THEME_PY
}

if [[ -n "$RESTORE_ALLMON_UI" ]]; then
    apply_allmon_interface --restore "$RESTORE_ALLMON_UI" "${COCKPIT_ARGS[@]}"
    exit 0
fi
if $REMOVE_ALLMON_UI; then
    apply_allmon_interface --remove "${COCKPIT_ARGS[@]}"
    exit 0
fi
if [[ -n "$RESTORE_ALLMON" ]]; then
    command -v python3 >/dev/null 2>&1 || { echo "Python 3 is required." >&2; exit 1; }
    apply_allmon_branding --restore "$RESTORE_ALLMON" "${COCKPIT_ARGS[@]}"
    exit
fi

if [[ -n "$RESTORE_WEBUI" ]]; then
    command -v python3 >/dev/null 2>&1 || { echo "Python 3 is required." >&2; exit 1; }
    apply_webui_branding --restore "$RESTORE_WEBUI"
    exit
fi

if [[ -n "$RESTORE_COCKPIT" ]]; then
    command -v python3 >/dev/null 2>&1 || { echo "Python 3 is required." >&2; exit 1; }
    apply_cockpit_branding --restore "$RESTORE_COCKPIT" "${COCKPIT_ARGS[@]}"
    exit
fi

if ! $SKIP_COCKPIT && [[ -d "${DESTDIR:-}/usr/share/cockpit" ]]; then
    command -v python3 >/dev/null 2>&1 || { echo "Python 3 is required for Cockpit branding." >&2; exit 1; }
fi
if ! $SKIP_WEBUI && [[ -d "${DESTDIR:-}/usr/share/asl-web-ui" ]]; then
    command -v python3 >/dev/null 2>&1 || { echo "Python 3 is required for ASL Web UI branding." >&2; exit 1; }
fi
if ! $SKIP_ALLMON && [[ -d "${DESTDIR:-}/usr/share/allmon3" ]]; then
    command -v python3 >/dev/null 2>&1 || { echo "Python 3 is required for Allmon3 branding." >&2; exit 1; }
fi
# Download and validate before changing any installed files.
command -v python3 >/dev/null 2>&1 || { echo "Python 3 is required to download the logo." >&2; exit 1; }
DASHBOARD_LOGO_FILE="$(mktemp)"
cleanup_logo() { rm -f -- "$DASHBOARD_LOGO_FILE"; }
trap cleanup_logo EXIT
python3 - "$LOGO_URL" "$DASHBOARD_LOGO_FILE" <<'ASL3_LOGO_DOWNLOAD_PY'
import struct
import sys
import urllib.request
from urllib.parse import urlparse
import zlib
from pathlib import Path

url,destination=sys.argv[1:]
try:
    if urlparse(url).scheme!='https':
        raise ValueError('Use an HTTPS raw GitHub image URL.')
    request=urllib.request.Request(url,headers={'User-Agent':'ASL3-dashboard-installer','Accept':'image/png'})
    with urllib.request.urlopen(request,timeout=30) as response:
        if urlparse(response.geturl()).scheme!='https':
            raise ValueError('The download redirected to a non-HTTPS URL.')
        data=response.read(10*1024*1024+1)
    if len(data)>10*1024*1024:
        raise ValueError('Logo exceeds the 10 MiB limit.')
    if not data.startswith(b'\x89PNG\r\n\x1a\n'):
        raise ValueError('The URL did not return a PNG. Use the raw image URL, not the GitHub page.')
    position=8;chunks=0;finished=False
    while position<len(data):
        if position+12>len(data):raise ValueError('Truncated PNG file.')
        length=struct.unpack('>I',data[position:position+4])[0]
        end=position+12+length
        if end>len(data):raise ValueError('Truncated PNG chunk.')
        kind=data[position+4:position+8]
        payload=data[position+8:position+8+length]
        crc=struct.unpack('>I',data[end-4:end])[0]
        if zlib.crc32(kind+payload)&0xffffffff!=crc:raise ValueError('Invalid PNG checksum.')
        if chunks==0:
            if kind!=b'IHDR' or length!=13:raise ValueError('Invalid PNG header.')
            width,height=struct.unpack('>II',payload[:8])
            if width==0 or height==0:raise ValueError('Empty PNG dimensions.')
        chunks+=1;position=end
        if kind==b'IEND':
            if length!=0 or end!=len(data):raise ValueError('Invalid PNG ending.')
            finished=True;break
    if not finished:raise ValueError('PNG file has no ending chunk.')
    Path(destination).write_bytes(data)
    print('Downloaded dashboard logo from GitHub; validated PNG ('+str(len(data))+' bytes).')
except Exception as error:
    sys.exit('Logo download failed: '+str(error))
ASL3_LOGO_DOWNLOAD_PY
if $ALLMON_ONLY; then
    if [[ ! -d "${DESTDIR:-}/usr/share/allmon3" ]]; then
        echo "Allmon3 is not installed." >&2; exit 1
    fi
    apply_allmon_branding "${COCKPIT_ARGS[@]}"
    apply_allmon_interface "${COCKPIT_ARGS[@]}"
    exit 0
fi
STAMP="$(date +%Y%m%d-%H%M%S)-$$"

mkdir -p "$WEB_ROOT/css" "$WEB_ROOT/js" "$WEB_ROOT/img" "$WEB_ROOT/reference"

backup() {
    if [ -f "$1" ]; then
        cp -p "$1" "$1.bak-$STAMP"
        echo "Backed up $1 -> $1.bak-$STAMP"
    fi
}

backup "$WEB_ROOT/index.html"
backup "$WEB_ROOT/css/cover.css"
backup "$WEB_ROOT/js/index.js"
backup "$WEB_ROOT/cs.html"
backup "$WEB_ROOT/reference/index.html"
backup "$WEB_ROOT/img/dashboard-logo.png"

install -m 644 "$DASHBOARD_LOGO_FILE" "$WEB_ROOT/img/dashboard-logo.png"

# ------------------------------------------------------------
# index.html
# ------------------------------------------------------------
cat > "$WEB_ROOT/index.html" <<'ASL3_HTML_EOF'
<!doctype html>
<html lang="en" data-theme="dark">
  <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <meta name="description" content="AllStarLink node dashboard: connections, administration and quick help.">
    <meta name="author" content="AllStarLink Inc.">
    <meta name="color-scheme" content="dark">
    <title>AllStarLink 3 | Debian 13</title>
    <link rel="icon" type="image/png" href="/asl3/img/dashboard-logo.png?v=simple-menu-4">
    <link href="/asl3/css/cover.css?v=simple-menu-4" rel="stylesheet">
  </head>
  <body class="link-page">
    <a class="skip-link" href="#your-tools">Skip to tools</a>
    <main class="linktree-shell">
      <header class="dashboard-header">
        <div class="brand-logo"><img src="/asl3/img/dashboard-logo.png?v=simple-menu-4" alt="AllStarLink" width="56" height="54"></div>
        <div class="brand-copy"><h1>AllStarLink 3 | Debian 13</h1><p>Your node dashboard</p></div>
      </header>

      <section id="your-tools" aria-labelledby="tools-title">
        <h2 id="tools-title" class="section-title">Your tools</h2>
        <nav class="link-list" aria-label="Quick links">
          <a id="allmon3-link" href="/allmon3/" class="link-button tool-link" target="_blank" rel="noopener noreferrer">
            <span class="tool-icon"><svg class="icon " viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true" focusable="false"><path d="M12 8v4M5 16v-4h14v4"/><rect x="8" y="2" width="8" height="6" rx="1.5"/><rect x="2" y="16" width="6" height="6" rx="1.5"/><rect x="9" y="16" width="6" height="6" rx="1.5"/><rect x="16" y="16" width="6" height="6" rx="1.5"/></svg></span>
            <span class="link-copy"><span class="link-title">Node Links</span><span class="link-meta">Allmon3 · View connections</span></span>
            <svg class="icon link-arrow" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true" focusable="false"><path d="m9 5 7 7-7 7"/></svg>
          </a>
          <a id="aslwebui-link" href="/asl-web-ui/" class="link-button tool-link" target="_blank" rel="noopener noreferrer">
            <span class="tool-icon"><svg class="icon " viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true" focusable="false"><path d="M4 6h16M4 12h16M4 18h16"/><circle cx="8" cy="6" r="2"/><circle cx="16" cy="12" r="2"/><circle cx="10" cy="18" r="2"/></svg></span>
            <span class="link-copy"><span class="link-title">Node Admin</span><span class="link-meta">ASL Web UI · Node settings</span></span>
            <svg class="icon link-arrow" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true" focusable="false"><path d="m9 5 7 7-7 7"/></svg>
          </a>
          <a id="cockpit-link" href="#COCKPIT" class="link-button tool-link" target="_blank" rel="noopener noreferrer">
            <span class="tool-icon"><svg class="icon tux-icon" viewBox="0 0 32 32" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true" focusable="false">
  <!-- Custom outline redrawn from the Simple Menu mockup. Transparent background. -->
  <path d="M5.8 23.5c.2-3.4 1.8-6.5 3.9-9.3 1.3-1.7 1.8-3.2 1.6-5.5C11 5 12.5 2.5 16 2.5s5 2.5 4.7 6.2c-.2 2.3.3 3.8 1.6 5.5 2.1 2.8 3.7 5.9 3.9 9.3"/>
  <path d="M12 12.1c.1 3-2.5 6.3-3.1 9.2-.2.9-.2 1.7-.1 2.3m11.2-11.5c-.1 3 2.5 6.3 3.1 9.2.2.9.2 1.7.1 2.3M12.1 29a15.9 15.9 0 0 0 7.8 0"/>
  <path d="M8.2 23c-1.5-1-2.4-.5-3 .8-.4.8-1.7.5-2 1.5-.3.8.3 1.3.1 2.1-.4 1.6.4 2.2 2 2.3 1.5.1 3.6 1.4 5.3.5 1.2-.6 1.5-2 .8-3.1L8.2 23Zm15.6 0c1.5-1 2.4-.5 3 .8.4.8 1.7.5 2 1.5.3.8-.3 1.3-.1 2.1.4 1.6-.4 2.2-2 2.3-1.5.1-3.6 1.4-5.3.5-1.2-.6-1.5-2-.8-3.1l3.2-4.1Z"/>
  <g fill="currentColor" stroke="none">
    <ellipse cx="13.8" cy="8" rx=".9" ry="1.2"/>
    <ellipse cx="18.2" cy="8" rx=".9" ry="1.2"/>
    <path d="M12.7 11.6c.9-.9 2.1-1.4 3.3-1.4s2.4.5 3.3 1.4c-.8 1.2-2 1.9-3.3 1.9s-2.5-.7-3.3-1.9Z"/>
  </g>
</svg></span>
            <span class="link-copy"><span class="link-title">Linux Admin</span><span class="link-meta">Cockpit · System settings</span></span>
            <svg class="icon link-arrow" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true" focusable="false"><path d="m9 5 7 7-7 7"/></svg>
          </a>
          <a href="/asl3/reference/" class="link-button tool-link" target="_blank" rel="noopener noreferrer">
            <span class="tool-icon"><svg class="icon " viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true" focusable="false"><path d="M12 5c-3-2-6-2-10-1v15c4-1 7-1 10 1 3-2 6-2 10-1V4c-4-1-7-1-10 1Z"/><path d="M12 5v15"/></svg></span>
            <span class="link-copy"><span class="link-title">Cheat Sheet</span><span class="link-meta">Commands & quick help</span></span>
            <svg class="icon link-arrow" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true" focusable="false"><path d="m9 5 7 7-7 7"/></svg>
          </a>
        </nav>
      </section>

      <section class="resources" aria-labelledby="resources-title">
        <h2 id="resources-title" class="section-title">Help &amp; community</h2>
        <nav class="resource-grid" aria-label="Help and community links">
          <a href="https://allstarlink.github.io" class="resource-link" target="_blank" rel="noopener noreferrer"><svg class="icon " viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true" focusable="false"><path d="M12 5c-3-2-6-2-10-1v15c4-1 7-1 10 1 3-2 6-2 10-1V4c-4-1-7-1-10 1Z"/><path d="M12 5v15"/></svg><span>Manual</span><svg class="icon resource-arrow" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true" focusable="false"><path d="m9 5 7 7-7 7"/></svg></a>
          <a href="https://community.allstarlink.org" class="resource-link" target="_blank" rel="noopener noreferrer"><svg class="icon " viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true" focusable="false"><path d="M21 11c0 5-5 9-11 8l-6 3 1-6c-2-2-3-3-3-5 0-5 4-8 10-8s9 3 9 8Z"/></svg><span>Forum</span><svg class="icon resource-arrow" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true" focusable="false"><path d="m9 5 7 7-7 7"/></svg></a>
          <a href="https://allstarlink.org" class="resource-link" target="_blank" rel="noopener noreferrer"><svg class="icon " viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true" focusable="false"><path d="M14 3h7v7M21 3 10 14M10 5H5a2 2 0 0 0-2 2v12a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-5"/></svg><span>AllStarLink</span><svg class="icon resource-arrow" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true" focusable="false"><path d="m9 5 7 7-7 7"/></svg></a>
          <a href="https://github.com/AllStarLink" class="resource-link" target="_blank" rel="noopener noreferrer"><svg class="icon " viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true" focusable="false"><path d="M9 20c-5 1-5-3-7-3m14 5v-4c0-1-.3-2-1-2 4-.5 6-2 6-6 0-2-.5-3-2-4 .3-1 .3-3-.2-4 0 0-1.5-.4-4 1a15 15 0 0 0-6 0C6.3 1.6 5 2 5 2c-.5 1-.5 3-.2 4-1.3 1-2 2-2 4 0 4 2 5.5 6 6-.7.6-1 1.5-1 2v4"/></svg><span>GitHub</span><svg class="icon resource-arrow" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true" focusable="false"><path d="m9 5 7 7-7 7"/></svg></a>
        </nav>
      </section>

      <a href="https://donorbox.org/allstarlink-donations?amount=24&amp;default_interval=a&amp;utm_campaign=donate_4&amp;utm_source=asl" class="support-link" target="_blank" rel="noopener noreferrer">
        <svg class="icon support-heart" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true" focusable="false"><path d="M20.8 4.6a5.5 5.5 0 0 0-7.8 0L12 5.7l-1.1-1.1a5.5 5.5 0 0 0-7.8 7.8L12 21l8.8-8.6a5.5 5.5 0 0 0 0-7.8Z"/></svg>
        <span class="link-copy"><span class="support-title">Support AllStarLink</span><span class="link-meta">Donate</span></span>
        <svg class="icon link-arrow" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true" focusable="false"><path d="m9 5 7 7-7 7"/></svg>
      </a>
      <footer class="page-footer">AllStarLink 3 | Debian 13 · Open-source software under the GPL, AGPLv3 and BSD licenses.</footer>
    </main>
    <script src="/asl3/js/index.js?v=simple-menu-4"></script>
  </body>
</html>
ASL3_HTML_EOF

# ------------------------------------------------------------
# css/cover.css
# ------------------------------------------------------------
cat > "$WEB_ROOT/css/cover.css" <<'ASL3_CSS_EOF'
/* Simple Menu: self-contained, mobile-first dashboard styling. */
:root {
  color-scheme: dark;
  --page-bg: #252527;
  --panel-bg: #2e2e31;
  --panel-hover: #38383d;
  --panel-border: #48484d;
  --text-main: #f5f5f7;
  --text-soft: #c4c4cb;
  --accent: #f34358;
  --focus: #f5f5f7;
  font-family: system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
}
*, *::before, *::after { box-sizing: border-box; }
html { min-height: 100%; scroll-behavior: smooth; }
body.link-page { margin: 0; min-width: 280px; background: var(--page-bg); color: var(--text-main); font-size: 16px; line-height: 1.5; }
button, a { -webkit-tap-highlight-color: transparent; touch-action: manipulation; }
a { color: inherit; text-decoration: none; }
button { font: inherit; }
.icon { width: 24px; height: 24px; display: block; flex: 0 0 auto; }
.linktree-shell { width: min(100%, 36rem); margin: 0 auto; padding: 24px 16px max(20px, env(safe-area-inset-bottom)); }
.dashboard-header { display: grid; grid-template-columns: 56px minmax(0, 1fr); align-items: center; gap: 12px; }
.brand-logo { width: 56px; height: 60px; display: grid; place-items: center; background: transparent; padding: 0; }
.brand-logo img { width: 100%; height: auto; display: block; }
.brand-copy { min-width: 0; }
.brand-copy h1 { margin: 0; font-size: clamp(1.2rem, 4.8vw, 1.65rem); line-height: 1.2; letter-spacing: -.025em; font-weight: 750; }
.brand-copy p { margin: 4px 0 0; font-size: .875rem; line-height: 1.3; color: var(--text-soft); }
.section-title { margin: 23px 0 10px; color: var(--text-soft); font-size: .8125rem; text-transform: uppercase; letter-spacing: .09em; line-height: 1.4; font-weight: 700; }
.link-list { display: grid; gap: 12px; }
.tool-link { display: grid; grid-template-columns: 44px minmax(0, 1fr) 18px; align-items: center; gap: 12px; width: 100%; min-height: 86px; padding: 14px; border: 1px solid var(--panel-border); border-radius: 16px; background: var(--panel-bg); transition: background-color .15s, border-color .15s; }
.tool-link:hover, .resource-link:hover, .support-link:hover { background: var(--panel-hover); }
.tool-icon { display: grid; place-items: center; width: 44px; height: 44px; color: var(--text-main); border-radius: 12px; }
.tool-icon .icon { width: 30px; height: 30px; }
.tool-icon .tux-icon { width: 32px; height: 32px; }
.link-copy { display: grid; min-width: 0; gap: 2px; }
.link-title { font-weight: 700; font-size: 1.125rem; line-height: 1.3; letter-spacing: -.01em; }
.link-meta { color: var(--text-soft); font-size: .8125rem; line-height: 1.5; overflow-wrap: anywhere; }
.link-arrow { width: 18px; height: 22px; justify-self: end; }
.resource-grid { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 10px; }
.resource-link { display: grid; grid-template-columns: 20px minmax(0, 1fr) 14px; align-items: center; gap: 8px; min-height: 58px; padding: 12px; border: 1px solid var(--panel-border); border-radius: 12px; background: var(--panel-bg); font-size: .875rem; font-weight: 650; }
.resource-link > .icon { width: 20px; height: 20px; }
.resource-link .resource-arrow { width: 14px; height: 18px; }
.resource-link span { overflow-wrap: anywhere; }
.support-link { display: grid; grid-template-columns: 32px minmax(0, 1fr) 18px; align-items: center; gap: 14px; min-height: 76px; margin-top: 22px; padding: 14px 16px; border: 1px solid var(--panel-border); border-radius: 16px; background: var(--panel-bg); }
.support-heart { color: var(--accent); width: 30px; height: 30px; }
.support-title { font-weight: 700; font-size: 1.0625rem; line-height: 1.4; }
.page-footer { margin-top: 18px; text-align: center; color: var(--text-soft); font-size: .75rem; line-height: 1.5; }
a:focus-visible, button:focus-visible { outline: 2px solid var(--focus); outline-offset: 4px; }
.skip-link { position: absolute; left: 16px; top: 8px; transform: translateY(-200%); z-index: 10; padding: 8px 16px; border-radius: 8px; background: var(--text-main); color: var(--page-bg); }
.skip-link:focus { transform: none; }
@media (min-width: 480px) {
  .linktree-shell { padding: 32px 24px; }
  .tool-link { min-height: 92px; gap: 16px; padding: 16px; }
  .link-title { font-size: 1.25rem; }
  .link-meta { font-size: .875rem; }
  .resource-link { font-size: 1rem; }
}
@media (max-width: 350px) {
  .linktree-shell { padding-inline: 12px; }
  .dashboard-header { gap: 10px; grid-template-columns: 48px minmax(0, 1fr); }
  .brand-logo { width: 48px; height: 52px; }
  .brand-copy p { font-size: .8125rem; }
  .tool-link { gap: 10px; padding-inline: 12px; }
  .resource-link { grid-template-columns: 20px minmax(0, 1fr); }
  .resource-link .resource-arrow { display: none; }
}
@media (prefers-reduced-motion: reduce) {
  html { scroll-behavior: auto; }
  .tool-link { transition: none; }
}
/* ASL3 shared login design. Same source embedded locally on every app origin.
 * Presentation only: native authentication, alerts, OTP and password managers
 * remain owned by Cockpit, ASL Web UI and Allmon3 respectively. */
:root {
  --asl-auth-bg:#252527; --asl-auth-panel:#2e2e31; --asl-auth-border:#48484d;
  --asl-auth-text:#f5f5f7; --asl-auth-muted:#c4c4cb;
  --asl-auth-button:#6f7378; --asl-auth-hover:#5f6368;
  --asl-auth-width:460px; --asl-auth-radius:16px; --asl-auth-control-radius:10px;
  --asl-auth-padding:24px; --asl-auth-logo-size:64px;
  --asl-auth-font:system-ui,-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;
}
/* The existing dashboard and app headers are the visual reference. */
.dashboard-header{grid-template-columns:var(--asl-auth-logo-size) minmax(0,1fr);gap:16px}
.dashboard-header .brand-logo{width:var(--asl-auth-logo-size);height:var(--asl-auth-logo-size)}
.dashboard-header .brand-copy h1{font:750 20px/1.25 var(--asl-auth-font);letter-spacing:-.02em}
.dashboard-header .brand-copy p{font:400 16px/1.4 var(--asl-auth-font);color:var(--asl-auth-muted)}

/* Full-page login surfaces; a long PAM/OTP conversation remains scrollable. */
body.login-pf {
  --content-width:var(--asl-auth-width); --gap:0px;
  display:grid; grid-template-areas:". banner ." ". login ." ". details ." ". recent .";
  grid-template-columns:minmax(16px,1fr) minmax(0,var(--asl-auth-width)) minmax(16px,1fr);
  grid-template-rows:repeat(4,auto); align-content:center; column-gap:0; row-gap:12px;
  min-block-size:100vh; min-block-size:100dvh; padding-block:32px;
  background:var(--asl-auth-bg)!important; color:var(--asl-auth-text);
  font:400 18px/1.45 var(--asl-auth-font); color-scheme:dark;
}
body.login-pf #badge{display:none} /* Same logo is placed inside the card below. */
.asl-login {
  display:flex; flex-direction:column; align-items:center; justify-content:center;
  min-height:100vh; min-height:100dvh; padding:32px 16px; gap:16px;
  background:var(--asl-auth-bg)!important; color:var(--asl-auth-text);
  font:400 18px/1.45 var(--asl-auth-font);
}
.asl-login>.asl-login-logo{display:none} /* Repeated in the card's brand header. */

/* One card geometry on all login screens, including the Allmon3 popup. */
body.login-pf #main, body.login-pf #recent-hosts,
.asl-login-card, #login-panel.login-dialog, #login-modal-content {
  box-sizing:border-box; width:100%; max-width:var(--asl-auth-width);
  padding:var(--asl-auth-padding); border:1px solid var(--asl-auth-border);
  border-radius:var(--asl-auth-radius); background:var(--asl-auth-panel);
  color:var(--asl-auth-text); box-shadow:0 12px 36px rgb(0 0 0 / 20%);
  font:400 18px/1.45 var(--asl-auth-font); text-align:left;
}
body.login-pf #main{inline-size:100%;margin:0}
body.login-pf #recent-hosts{margin:0}
body.login-pf #login-details{inline-size:100%;padding:16px 24px;margin:0;border:1px solid var(--asl-auth-border);border-radius:16px;background:var(--asl-auth-panel);color:var(--asl-auth-muted)}
.asl-login-card{display:grid;gap:20px}
#login-panel.login-dialog{width:min(calc(100vw - 32px),var(--asl-auth-width));margin:auto!important;max-height:calc(100dvh - 32px)}
#login-panel::backdrop{background:rgb(0 0 0 / 60%)}

/* Brand block: a 64px local logo, one identity and an app-specific subtitle. */
body.login-pf #brand, .asl-login-card .asl-brand, .asl-auth-brand {
  box-sizing:border-box;min-height:64px;margin:0 0 20px;padding:0 0 0 80px;
  background-image:var(--asl-auth-logo);background-repeat:no-repeat;
  background-position:left center;background-size:64px auto;
  display:flex;flex-direction:column;justify-content:center;gap:4px;
  text-align:left;text-transform:none;letter-spacing:-.02em;
}
body.login-pf #brand{font-size:0;line-height:0}
body.login-pf #brand::before, .asl-login-card .asl-brand>div::before, .asl-auth-brand strong {
  content:"AllStarLink 3 | Debian 13";display:block;
  font:750 20px/1.25 var(--asl-auth-font);color:var(--asl-auth-text);letter-spacing:-.02em;
}
body.login-pf #brand::after{
  content:"Cockpit · Linux administration";display:block;margin:0;
  font:400 16px/1.4 var(--asl-auth-font);color:var(--asl-auth-muted);letter-spacing:normal;
}
.asl-login-card .asl-brand{margin:0}
.asl-login-card .asl-brand b{display:none}
.asl-login-card .asl-brand span,.asl-auth-brand span{
  display:block;font:400 16px/1.4 var(--asl-auth-font);color:var(--asl-auth-muted);letter-spacing:normal;
}
.asl-auth-brand{padding-left:0;flex-direction:row;align-items:center;justify-content:flex-start;gap:16px}
.asl-auth-brand img{display:block;flex:0 0 64px;width:64px;height:64px;object-fit:contain;background:transparent}
.asl-auth-brand>div{min-width:0}
.asl-auth-brand strong{content:normal}

/* Readable labels and identical fields, including the native OTP inputs. */
:is(body.login-pf #main,.asl-login-card,#login-panel,#login-modal-content) label {
  color:var(--asl-auth-text);font:550 18px/1.4 var(--asl-auth-font);
}
:is(body.login-pf #main,.asl-login-card,#login-panel,#login-modal-content) input:not([type=checkbox]):not([type=radio]):not([type=hidden]),
:is(body.login-pf #main,.asl-login-card,#login-panel,#login-modal-content) select {
  box-sizing:border-box;width:100%;max-width:100%;min-height:48px;padding:10px 12px;
  font:400 18px/1.3 var(--asl-auth-font);background:var(--asl-auth-bg);color:var(--asl-auth-text);
  border:1px solid #727279;border-radius:var(--asl-auth-control-radius);box-shadow:none;
}
body.login-pf #main .control-label{display:block;min-block-size:0;padding:0;margin:0 0 6px;white-space:normal}
body.login-pf #main .form-group{margin:0 0 16px}
.asl-login-card .pf-v6-c-form{gap:16px}
.asl-login-card .pf-v6-c-form__label{padding-bottom:6px}
#login-panel label{display:block;margin:16px 0 6px}
#login-panel :is(.dialog-title h2),#login-modal-content .modal-title {
  font:700 20px/1.3 var(--asl-auth-font);letter-spacing:normal;margin:0;
}
#login-panel .dialog-title{margin-bottom:4px}
#login-panel>p{font-size:16px;color:var(--asl-auth-muted);margin:8px 0 0}

/* Full-width primary action and matching secondary controls. */
body.login-pf #login-button, body.login-pf #login-again,
.asl-login-card .pf-v6-c-button.pf-m-primary,
#login-panel button[type=submit], #login-modal-content button[type=submit] {
  --pf-v6-c-button--m-primary--BackgroundColor:var(--asl-auth-button);
  --pf-v6-c-button--m-primary--Color:#fff;
  box-sizing:border-box;width:100%;min-height:48px;block-size:auto;
  padding:10px 14px;border:1px solid #858990;border-radius:10px;
  background:var(--asl-auth-button);color:#fff;
  font:650 18px/1.3 var(--asl-auth-font);box-shadow:none;
}
body.login-pf #login-button:hover:enabled,.asl-login-card .pf-v6-c-button.pf-m-primary:hover:enabled,
#login-panel button[type=submit]:hover:enabled,#login-modal-content button[type=submit]:hover:enabled{background:var(--asl-auth-hover)}
body.login-pf #main .login-actions{display:flex;flex-direction:column;gap:12px;align-items:stretch;padding-top:4px;margin:0}
body.login-pf #login-button{flex-basis:auto}
#login-panel .actions{display:grid;grid-template-columns:1fr;gap:12px;margin-top:16px}
#login-panel #login-cancel{font:650 18px/1.3 var(--asl-auth-font);padding:10px 14px;min-height:48px;background:transparent;border:1px solid var(--asl-auth-muted);color:var(--asl-auth-text);border-radius:10px}
body.login-pf #login-password-toggle{min-width:48px;min-height:48px;border:1px solid #727279;border-radius:10px;background:var(--asl-auth-bg);color:var(--asl-auth-text)}
:is(body.login-pf #main,.asl-login-card,#login-panel,#login-modal-content) :is(input,select,button,a):focus-visible{outline:3px solid var(--asl-auth-text);outline-offset:3px}
:is(body.login-pf #main,.asl-login-card,#login-panel,#login-modal-content) button:disabled{opacity:.6}
.asl-login-foot{font:400 16px/1.45 var(--asl-auth-font);color:var(--asl-auth-muted);width:100%;max-width:460px;margin:0;text-align:center}

/* Match stock Allmon3's login dialog without changing its form or callbacks. */
#loginModal .modal-dialog{width:100%;max-width:492px;padding:16px;margin:0 auto;min-height:100%;display:flex;align-items:center}
#loginModal #loginBox{width:100%;min-width:0}
#login-modal-content .modal-header{padding:0 0 12px;border:0}
#login-modal-content .modal-body{padding:0}
#login-modal-content .modal-footer{padding:16px 0 0;border:0;display:grid;grid-template-columns:1fr;gap:12px}
#login-modal-content .modal-footer>*{margin:0;width:100%;min-height:48px;border-radius:10px;font:650 18px/1.3 var(--asl-auth-font)}
#login-modal-content .row{display:flex;flex-direction:column;align-items:stretch!important;margin:0 0 16px;gap:6px}
#login-modal-content :is(.col-4,.col-6){width:100%;max-width:100%;padding:0;text-align:left!important}
#login-modal-content br{display:none}
@media(max-width:479px){
  :root{--asl-auth-padding:20px}
  body.login-pf{padding-block:16px}
  .asl-login{padding-block:16px}
}

ASL3_CSS_EOF

# ------------------------------------------------------------
# js/index.js
# ------------------------------------------------------------
cat > "$WEB_ROOT/js/index.js" <<'ASL3_JS_EOF'
/* AllStarLink dashboard links. The dashboard always uses the dark theme. */
(function () {
    "use strict";
    function initializeDashboard() {
        const hostname = window.location.hostname || "node12345.local";
        const host = hostname.includes(":") && !hostname.startsWith("[")
            ? "[" + hostname + "]" : hostname;
        const origin = window.location.protocol === "http:" || window.location.protocol === "https:"
            ? window.location.origin : "http://" + host;
        const links = [
            ["allmon3-link", new URL("/allmon3/", origin).href],
            ["aslwebui-link", new URL("/asl-web-ui/", origin).href],
            ["cockpit-link", "https://" + host + ":9090/"]
        ];
        for (const [id, href] of links) {
            const element = document.getElementById(id);
            if (element) {
                element.href = href;
                element.target = "_blank";
                element.rel = "noopener noreferrer";
            }
        }
    }
    if (document.readyState === "loading") {
        document.addEventListener("DOMContentLoaded", initializeDashboard, { once: true });
    } else {
        initializeDashboard();
    }
})();
ASL3_JS_EOF

# ------------------------------------------------------------
# cs.html (embedded cheat sheet; no separate file or download needed)
# ------------------------------------------------------------
cat > "$WEB_ROOT/cs.html" <<'ASL3_CHEAT_SHEET_EOF'
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="color-scheme" content="dark"><title>AllStarLink 3 | Debian 13 · Cheat Sheet</title>
<link rel="icon" type="image/png" href="/asl3/img/dashboard-logo.png?v=simple-menu-4">
<style>
:root{--bg:#252527;--paper:#2e2e31;--text:#f5f5f7;--muted:#c4c4cb;--line:#444449;--accent:#ededf2;--code:#343438;--warn:#37332b;--warntext:#ead8ad;--warnline:#625640;color-scheme:dark}
html{font-size:12pt}*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--text);font:17px/1.5 system-ui,-apple-system,Segoe UI,sans-serif}header{background:var(--paper);color:var(--text);border-bottom:1px solid var(--line);padding:36px max(24px,calc((100% - 1380px)/2)) 30px}.eyebrow{font-size:12pt;letter-spacing:.13em;text-transform:uppercase;color:var(--muted)}h1{font-size:clamp(1.9rem,4vw,3rem);line-height:1.12;margin:10px 0 14px}header p{margin:0;max-width:850px;color:var(--muted)}main{max-width:1428px;margin:auto;padding:24px}.panel{background:var(--paper);border:1px solid var(--line);padding:20px 24px;border-radius:12px;margin-bottom:20px}.toolbar{background:var(--paper);border:1px solid var(--line);border-radius:12px;padding:16px;margin:20px 0;display:flex;gap:12px;flex-wrap:wrap;align-items:end;box-shadow:0 4px 16px #0000000b}label{display:grid;gap:5px;font-size:12pt;font-weight:650}input,select,button{font:inherit;color:inherit}input,select{border:1px solid var(--line);background:var(--paper);border-radius:6px;padding:9px;min-width:100px}button{border:1px solid var(--line);border-radius:6px;background:var(--code);padding:8px 12px;cursor:pointer}button:hover{background:#414146;border-color:#58585f}button:focus-visible,input:focus-visible,select:focus-visible,a:focus-visible{outline:3px solid var(--accent);outline-offset:2px}nav{display:flex;gap:8px;flex-wrap:wrap;margin:18px 0}nav a{font-size:12pt;background:var(--paper);padding:7px 11px;border:1px solid var(--line);border-radius:18px}a{color:var(--accent);text-decoration:underline;text-underline-offset:3px}h2{font-size:1.35rem;margin:28px 0 12px;scroll-margin-top:20px}h3{font-size:1.05rem}.command-section{margin-bottom:24px;scroll-margin-top:20px}.table-wrap{border:1px solid var(--line);border-radius:10px;overflow-x:auto;background:var(--paper)}table{width:100%;border-collapse:collapse;text-align:left;font-size:12pt}th{background:var(--code);color:var(--muted);font-size:12pt;letter-spacing:.04em;text-transform:uppercase}td,th{padding:13px 15px;border-bottom:1px solid var(--line);vertical-align:top}tr:last-child td{border-bottom:0}td:first-child{width:31%;min-width:230px}td:nth-child(2){width:23%}td:last-child{width:92px}tbody tr:nth-child(even){background:color-mix(in srgb,var(--code) 38%,var(--paper))}code,pre{font:12pt/1.5 ui-monospace,SFMono-Regular,Consolas,monospace}code{background:var(--code);padding:2px 5px;border-radius:4px;overflow-wrap:anywhere}td code{display:block;background:transparent;padding:0;color:var(--accent);font-weight:600;white-space:pre-wrap}pre{background:var(--code);padding:16px;white-space:pre-wrap;overflow-wrap:anywhere;border-radius:7px}.copy{font-size:12pt;padding:2px 8px;margin-top:8px;color:var(--muted)}.badge{display:inline-block;background:var(--code);padding:3px 8px;border-radius:14px;font-size:12pt;white-space:nowrap}.source{font-size:12pt;white-space:nowrap}details{border-top:1px solid var(--line);padding:14px 0}summary{font-weight:650;cursor:pointer}.columns{display:grid;grid-template-columns:1fr 1fr;gap:20px}.columns p{margin-top:0}.columns li{margin-bottom:6px}footer{color:var(--muted);font-size:12pt;padding:20px 0 35px}[hidden]{display:none!important}.source-list{columns:2;padding-left:22px}.source-list li{margin-bottom:9px}#toast{position:fixed;bottom:20px;right:20px;background:var(--text);color:var(--paper);padding:10px 18px;border-radius:8px;z-index:5}
@media(max-width:700px){main{padding:14px}header{padding:28px 20px}.columns{grid-template-columns:1fr}.source-list{columns:1}.toolbar{position:static}td,th{padding:10px}td:first-child{min-width:190px}}
@media print{:root{--bg:#fff;--paper:#fff;--text:#000;--muted:#333;--line:#bbb;--accent:#000;--code:#f7f7f7;--warn:#fff;--warntext:#000;--warnline:#bbb;color-scheme:light}body{font-size:12pt}header{background:#fff;color:#000;padding:0}header p,.eyebrow{color:#333}main{max-width:none;padding:0}.toolbar,nav,.copy,#toast{display:none!important}.table-wrap{overflow:visible}table{font-size:12pt}tr{break-inside:avoid}thead{display:table-header-group}.source{display:none}.panel{padding:12px}.columns{display:block}h2{break-after:avoid}.command-section{scroll-margin-top:0}td,th{padding:7px}footer{font-size:12pt}code,pre{font-size:12pt}}

.connection-modes table{table-layout:fixed;min-width:540px}
.connection-modes thead th:first-child{width:28%}
.connection-modes tbody th{background:transparent;color:var(--text);text-transform:none;letter-spacing:normal;font-weight:700}
.connection-modes td,.connection-modes td:first-child,.connection-modes td:nth-child(2),.connection-modes td:last-child{width:auto;min-width:0}
@media print{.connection-modes table{min-width:0}}


.reference-header{display:flex;align-items:center;gap:24px}
.reference-logo{display:block;flex:0 0 84px;background:transparent}
.reference-logo img{display:block;width:84px;max-width:100%;height:auto}
.reference-heading{min-width:0}
@media(max-width:600px){.reference-header{gap:16px;align-items:flex-start}.reference-logo{flex-basis:64px}.reference-logo img{width:64px}.reference-heading h1{font-size:clamp(1.45rem,5.5vw,2rem)}}
</style></head><body>
<header class="reference-header">
<a class="reference-logo" href="/" aria-label="Open the AllStarLink dashboard"><img src="/asl3/img/dashboard-logo.png?v=simple-menu-4" alt="AllStarLink" width="84" height="80"></a>
<div class="reference-heading"><div class="eyebrow">Radio operator &amp; node administrator reference</div><h1>AllStarLink + SHARI</h1></div>
</header>
<main>
<section id="connection-modes" class="panel connection-modes" aria-labelledby="connection-modes-title">
<h2 id="connection-modes-title" style="margin-top:0">Connection modes at a glance</h2>
<div class="table-wrap"><table>
<thead><tr><th scope="col">Mode</th><th scope="col">You hear them</th><th scope="col">They hear you</th><th scope="col">Your other connected nodes hear them</th></tr></thead>
<tbody>
<tr><th scope="row">Connect / Transceive</th><td>Yes</td><td>Yes</td><td>Yes</td></tr>
<tr><th scope="row">Monitor</th><td>Yes</td><td>No</td><td>Yes</td></tr>
<tr><th scope="row">Local Monitor</th><td>Yes</td><td>No</td><td>No</td></tr>
</tbody></table></div>
<h3>Permanent — automatic redial</h3>
<p>Adding <strong>Permanent</strong> to any of those modes is like telling your phone: <strong>“If this call drops, keep redialing.”</strong></p>
</section>


<nav aria-label="Quick navigation"><a href="#connection-modes">Connection modes</a><a href="#wifi-commands">Wi-Fi commands</a><a href="#dtmf-core">DTMF · core</a><a href="#dtmf-asl-suggested">DTMF · ASL suggested</a><a href="#dtmf-sample-configuration">DTMF · sample configuration</a><a href="#asterisk-cli">Asterisk CLI</a><a href="#radio-driver-tuning">Radio driver tuning</a><a href="#linux-allstarlink">Linux · AllStarLink</a><a href="#shari-programming">SHARI · programming</a><a href="#sources">Sources</a></nav>
<section id="operator" class="panel"><h2 style="margin-top:0">Use the right command layer</h2><div class="columns"><div><p><strong>DTMF:</strong> Hold your handheld PTT, enter the complete keypad sequence, then release and listen. <code>&lt;REMOTE&gt;</code> is the destination node. Core codes assume the usual <code>*</code> start character. <code>*30</code> can select the last node used by a previous command; verify the context before using shorthand.</p></div><div><p><strong>Asterisk:</strong> Enter commands at <code>*CLI&gt;</code>, or wrap them from Linux: <code>sudo asterisk -rx "rpt stats &lt;LOCAL&gt;"</code>.</p><p><strong>Linux:</strong> Enter at your SSH shell. <code>sa818-menu</code> programs RF settings; <code>simpleusb-tune-menu</code> adjusts the audio/signalling path.</p></div></div></section>


<div id="command-results"><section id="wifi-commands" class="command-section" data-group="Linux · Wi-Fi configuration"><h2>Linux · Wi-Fi configuration</h2><div class="table-wrap"><table><thead><tr><th scope="col">Command / method</th><th scope="col">Purpose</th><th scope="col">Details</th><th scope="col">Use in</th></tr></thead><tbody><tr data-kind="Linux"><td><code data-template="sudo nmcli dev wifi list --rescan yes">sudo nmcli dev wifi list --rescan yes</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Rescan and list nearby Wi-Fi networks</td><td>Run in the Linux / SSH shell. Forces a fresh scan; requires NetworkManager and a Wi-Fi adapter. <a class="source" href="https://networkmanager.dev/docs/api/latest/nmcli.html" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="sudo nmtui">sudo nmtui</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Open the network configuration menu</td><td>Run in the Linux / SSH shell. Choose Activate a connection to select Wi-Fi, or Edit a connection to change saved settings. Requires NetworkManager. <a class="source" href="https://networkmanager.dev/docs/api/latest/nmtui.html" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr></tbody></table></div></section><section id="dtmf-core" class="command-section" data-group="DTMF · core"><h2>DTMF · core</h2><div class="table-wrap"><table><thead><tr><th scope="col">Command / method</th><th scope="col">Purpose</th><th scope="col">Details</th><th scope="col">Use in</th></tr></thead><tbody><tr data-kind="DTMF"><td><code data-template="*1&lt;REMOTE&gt;">*1&lt;REMOTE&gt;</code></td><td>Disconnect a node</td><td>ilink,1 <a class="source" href="https://allstarlink.github.io/basics/standardcommands/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">DTMF</span></td></tr><tr data-kind="DTMF"><td><code data-template="*2&lt;REMOTE&gt;">*2&lt;REMOTE&gt;</code></td><td>Connect for listening</td><td>ilink,2 <a class="source" href="https://allstarlink.github.io/basics/standardcommands/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">DTMF</span></td></tr><tr data-kind="DTMF"><td><code data-template="*3&lt;REMOTE&gt;">*3&lt;REMOTE&gt;</code></td><td>Connect for two-way audio</td><td>ilink,3 <a class="source" href="https://allstarlink.github.io/basics/standardcommands/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">DTMF</span></td></tr><tr data-kind="DTMF"><td><code data-template="*4&lt;REMOTE&gt;">*4&lt;REMOTE&gt;</code></td><td>Control a linked remote node</td><td>ilink,4; # restores local decoding <a class="source" href="https://allstarlink.github.io/basics/standardcommands/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">DTMF</span></td></tr><tr data-kind="DTMF"><td><code data-template="*70">*70</code></td><td>Report local links</td><td>ilink,5 <a class="source" href="https://allstarlink.github.io/basics/standardcommands/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">DTMF</span></td></tr><tr data-kind="DTMF"><td><code data-template="*99">*99</code></td><td>Phone-mode PTT</td><td>cop,6; applies to phone connections <a class="source" href="https://allstarlink.github.io/basics/standardcommands/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">DTMF</span></td></tr><tr data-kind="DTMF"><td><code data-template="#">#</code></td><td>Exit remote command mode</td><td>Also ends digit collection; phone PTT behavior depends on call mode <a class="source" href="https://allstarlink.github.io/basics/standardcommands/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">DTMF</span></td></tr></tbody></table></div></section><section id="dtmf-asl-suggested" class="command-section" data-group="DTMF · ASL suggested"><h2>DTMF · ASL suggested</h2><div class="table-wrap"><table><thead><tr><th scope="col">Command / method</th><th scope="col">Purpose</th><th scope="col">Details</th><th scope="col">Use in</th></tr></thead><tbody><tr data-kind="DTMF"><td><code data-template="*71">*71</code></td><td>Disconnect every link</td><td>Suggested / configurable: ilink,6 <a class="source" href="https://allstarlink.github.io/basics/standardcommands/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">DTMF</span></td></tr><tr data-kind="DTMF"><td><code data-template="*72">*72</code></td><td>Identify the last active node</td><td>Suggested / configurable: ilink,7 <a class="source" href="https://allstarlink.github.io/basics/standardcommands/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">DTMF</span></td></tr><tr data-kind="DTMF"><td><code data-template="*73">*73</code></td><td>Report the full link network</td><td>Suggested / configurable: ilink,15 <a class="source" href="https://allstarlink.github.io/basics/standardcommands/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">DTMF</span></td></tr><tr data-kind="DTMF"><td><code data-template="*74">*74</code></td><td>Restore disconnected links</td><td>Suggested / configurable: ilink,16 <a class="source" href="https://allstarlink.github.io/basics/standardcommands/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">DTMF</span></td></tr><tr data-kind="DTMF"><td><code data-template="*75&lt;REMOTE&gt;">*75&lt;REMOTE&gt;</code></td><td>Listen locally to a node</td><td>Suggested / configurable: ilink,8 <a class="source" href="https://allstarlink.github.io/basics/standardcommands/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">DTMF</span></td></tr><tr data-kind="DTMF"><td><code data-template="*80">*80</code></td><td>Announce identification</td><td>Suggested / configurable: status; scope depends on mapping <a class="source" href="https://allstarlink.github.io/basics/standardcommands/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">DTMF</span></td></tr><tr data-kind="DTMF"><td><code data-template="*81">*81</code></td><td>Announce time</td><td>Suggested / configurable: status; scope depends on mapping <a class="source" href="https://allstarlink.github.io/basics/standardcommands/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">DTMF</span></td></tr><tr data-kind="DTMF"><td><code data-template="*980">*980</code></td><td>Announce software version</td><td>Suggested / configurable: status,3 <a class="source" href="https://allstarlink.github.io/basics/standardcommands/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">DTMF</span></td></tr><tr data-kind="DTMF"><td><code data-template="*5&lt;MACRO&gt;">*5&lt;MACRO&gt;</code></td><td>Run a configured macro</td><td>Suggested / configurable: Macro must exist in the node configuration <a class="source" href="https://allstarlink.github.io/basics/standardcommands/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">DTMF</span></td></tr></tbody></table></div></section><section id="dtmf-sample-configuration" class="command-section" data-group="DTMF · sample configuration"><h2>DTMF · sample configuration</h2><div class="table-wrap"><table><thead><tr><th scope="col">Command / method</th><th scope="col">Purpose</th><th scope="col">Details</th><th scope="col">Use in</th></tr></thead><tbody><tr data-kind="DTMF"><td><code data-template="*721">*721</code></td><td>Network identification</td><td>Sample rpt.conf mapping; installed files may differ. status,1 <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/configs/rpt/rpt.conf" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">DTMF</span></td></tr><tr data-kind="DTMF"><td><code data-template="*722">*722</code></td><td>Network time</td><td>Sample rpt.conf mapping; installed files may differ. status,2 <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/configs/rpt/rpt.conf" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">DTMF</span></td></tr><tr data-kind="DTMF"><td><code data-template="*723">*723</code></td><td>Software announcement</td><td>Sample rpt.conf mapping; installed files may differ. status,3 <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/configs/rpt/rpt.conf" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">DTMF</span></td></tr><tr data-kind="DTMF"><td><code data-template="*724">*724</code></td><td>GPS announcement</td><td>Sample rpt.conf mapping; installed files may differ. status,4 <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/configs/rpt/rpt.conf" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">DTMF</span></td></tr><tr data-kind="DTMF"><td><code data-template="*725">*725</code></td><td>Last DTMF user</td><td>Sample rpt.conf mapping; installed files may differ. status,5 <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/configs/rpt/rpt.conf" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">DTMF</span></td></tr><tr data-kind="DTMF"><td><code data-template="*711">*711</code></td><td>Local identification</td><td>Sample rpt.conf mapping; installed files may differ. status,11 <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/configs/rpt/rpt.conf" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">DTMF</span></td></tr><tr data-kind="DTMF"><td><code data-template="*712">*712</code></td><td>Local time</td><td>Sample rpt.conf mapping; installed files may differ. status,12 <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/configs/rpt/rpt.conf" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">DTMF</span></td></tr><tr data-kind="DTMF"><td><code data-template="*713">*713</code></td><td>Local link report</td><td>Sample rpt.conf mapping; installed files may differ. status,13 <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/configs/rpt/rpt.conf" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">DTMF</span></td></tr><tr data-kind="DTMF"><td><code data-template="*714">*714</code></td><td>Local full link report</td><td>Sample rpt.conf mapping; installed files may differ. status,14 <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/configs/rpt/rpt.conf" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">DTMF</span></td></tr></tbody></table></div></section><section id="asterisk-cli" class="command-section" data-group="Asterisk CLI"><h2>Asterisk CLI</h2><div class="table-wrap"><table><thead><tr><th scope="col">Command / method</th><th scope="col">Purpose</th><th scope="col">Details</th><th scope="col">Use in</th></tr></thead><tbody><tr data-kind="Asterisk"><td><code data-template="rpt debug level {0-7}">rpt debug level {0-7}</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Legacy app_rpt debug control; prefer core set debug on ASL3</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. Present in inspected source; may be absent in your release. <a class="source" href="https://github.com/AllStarLink/app_rpt/tree/master/apps/app_rpt" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="rpt dump &lt;LOCAL&gt;">rpt dump &lt;LOCAL&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Write repeater diagnostics to log</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/tree/master/apps/app_rpt" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="rpt stats &lt;LOCAL&gt;">rpt stats &lt;LOCAL&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Node counters</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/tree/master/apps/app_rpt" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="rpt nodes &lt;LOCAL&gt;">rpt nodes &lt;LOCAL&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Direct and indirect links</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/tree/master/apps/app_rpt" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="rpt xnode &lt;LOCAL&gt;">rpt xnode &lt;LOCAL&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Extended link information</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/tree/master/apps/app_rpt" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="rpt localnodes">rpt localnodes</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Configured local node numbers</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/tree/master/apps/app_rpt" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="rpt lstats &lt;LOCAL&gt;">rpt lstats &lt;LOCAL&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Link counters</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/tree/master/apps/app_rpt" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="rpt restart">rpt restart</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Restart repeater application</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/tree/master/apps/app_rpt" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="rpt fun &lt;LOCAL&gt; &lt;command&gt;">rpt fun &lt;LOCAL&gt; &lt;command&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Inject a configured DTMF command</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/tree/master/apps/app_rpt" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="rpt fun1 &lt;LOCAL&gt; &lt;command&gt;">rpt fun1 &lt;LOCAL&gt; &lt;command&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Alternate DTMF injection; consult installed help</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/tree/master/apps/app_rpt" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="rpt playback &lt;LOCAL&gt; &lt;sound_file_base_name&gt;">rpt playback &lt;LOCAL&gt; &lt;sound_file_base_name&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Play audio across links</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/tree/master/apps/app_rpt" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="rpt cmd &lt;LOCAL&gt; &lt;cmd-name&gt; &lt;cmd-index&gt; &lt;cmd-args&gt;">rpt cmd &lt;LOCAL&gt; &lt;cmd-name&gt; &lt;cmd-index&gt; &lt;cmd-args&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Call a function method directly</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/tree/master/apps/app_rpt" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="rpt set variable &lt;LOCAL&gt; &lt;name=value&gt; [&lt;name=value&gt;...]">rpt set variable &lt;LOCAL&gt; &lt;name=value&gt; [&lt;name=value&gt;...]</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Set node channel variable</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/tree/master/apps/app_rpt" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="rpt show variables &lt;LOCAL&gt;">rpt show variables &lt;LOCAL&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Inspect node channel variables</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/tree/master/apps/app_rpt" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="rpt show channels &lt;LOCAL&gt;">rpt show channels &lt;LOCAL&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Inspect node channels</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/tree/master/apps/app_rpt" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="rpt lookup &lt;REMOTE&gt;">rpt lookup &lt;REMOTE&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Resolve a node address</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/tree/master/apps/app_rpt" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="rpt localplay &lt;LOCAL&gt; &lt;sound_file_base_name&gt;">rpt localplay &lt;LOCAL&gt; &lt;sound_file_base_name&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Play local audio</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/tree/master/apps/app_rpt" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="rpt sendall &lt;LOCAL&gt; &lt;Text Message&gt;">rpt sendall &lt;LOCAL&gt; &lt;Text Message&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Send text to all links</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/tree/master/apps/app_rpt" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="rpt sendtext &lt;LOCAL&gt; &lt;REMOTE&gt; &lt;Text Message&gt;">rpt sendtext &lt;LOCAL&gt; &lt;REMOTE&gt; &lt;Text Message&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Send text to one node</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/tree/master/apps/app_rpt" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="rpt page &lt;LOCAL&gt; &lt;baud&gt; &lt;capcode&gt; &lt;[ANT]Text....&gt;">rpt page &lt;LOCAL&gt; &lt;baud&gt; &lt;capcode&gt; &lt;[ANT]Text....&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Send POCSAG page</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/tree/master/apps/app_rpt" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="rpt show version">rpt show version</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>app_rpt version</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/tree/master/apps/app_rpt" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="rpt auth show &lt;LOCAL&gt;">rpt auth show &lt;LOCAL&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Authentication session status</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. Present in inspected source; may be absent in your release. <a class="source" href="https://github.com/AllStarLink/app_rpt/tree/master/apps/app_rpt" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="rpt auth logout &lt;LOCAL&gt;">rpt auth logout &lt;LOCAL&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Clear authentication session</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. Present in inspected source; may be absent in your release. <a class="source" href="https://github.com/AllStarLink/app_rpt/tree/master/apps/app_rpt" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="rpt show registrations">rpt show registrations</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>HTTP registration status</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://allstarlink.github.io/basics/commands/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="susb key">susb key</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Simulate receiver activity</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. Simulates RX (not a direct PTT toggle); can cause downstream transmission. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_simpleusb.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="susb unkey">susb unkey</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Stop simulated receiver activity</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_simpleusb.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="susb tune &lt;function&gt;">susb tune &lt;function&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Adjust SimpleUSB</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_simpleusb.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="susb active [device-name]">susb active [device-name]</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Inspect or select SimpleUSB interface</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_simpleusb.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="susb show settings">susb show settings</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Inspect SimpleUSB configuration</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_simpleusb.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="radio key">radio key</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Simulate receiver activity</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. Simulates RX (not a direct PTT toggle); can cause downstream transmission. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_usbradio.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="radio unkey">radio unkey</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Stop simulated receiver activity</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_usbradio.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="radio tune &lt;function&gt;">radio tune &lt;function&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Adjust USBRadio</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_usbradio.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="radio active [device-name]">radio active [device-name]</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Inspect or select USBRadio interface</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_usbradio.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="radio show settings">radio show settings</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Inspect USBRadio configuration</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_usbradio.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="radio set xdebug [level]">radio set xdebug [level]</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Set DSP diagnostic level</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_usbradio.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="echolink dbdump [nodename|callsign|ipaddr]">echolink dbdump [nodename|callsign|ipaddr]</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>List EchoLink directory</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_echolink.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="echolink dbget &lt;nodename|callsign|ipaddr&gt; &lt;lookup-data&gt;">echolink dbget &lt;nodename|callsign|ipaddr&gt; &lt;lookup-data&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Look up EchoLink entry</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_echolink.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="echolink show nodes">echolink show nodes</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Connected EchoLink stations</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_echolink.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="echolink show stats">echolink show stats</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>EchoLink counters</td><td>Asterisk console, or wrap with sudo asterisk -rx &quot;COMMAND&quot;. Version/module dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_echolink.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr></tbody></table></div></section><section id="radio-driver-tuning" class="command-section" data-group="Radio driver tuning"><h2>Radio driver tuning</h2><div class="table-wrap"><table><thead><tr><th scope="col">Command / method</th><th scope="col">Purpose</th><th scope="col">Details</th><th scope="col">Use in</th></tr></thead><tbody><tr data-kind="Asterisk"><td><code data-template="susb tune rx">susb tune rx</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>RX </td><td>Low-level tuning; prefer the matching Linux tune menu. Driver/build dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_simpleusb.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="susb tune rxd">susb tune rxd</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>RX d</td><td>Low-level tuning; prefer the matching Linux tune menu. Driver/build dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_simpleusb.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="susb tune txa">susb tune txa</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>TX a</td><td>Low-level tuning; prefer the matching Linux tune menu. Driver/build dependent. Optional level 0–999. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_simpleusb.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="susb tune txb">susb tune txb</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>TX b</td><td>Low-level tuning; prefer the matching Linux tune menu. Driver/build dependent. Optional level 0–999. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_simpleusb.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="susb tune flash">susb tune flash</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>flash</td><td>Low-level tuning; prefer the matching Linux tune menu. Driver/build dependent. May transmit test audio. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_simpleusb.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="susb tune swap">susb tune swap</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>swap</td><td>Low-level tuning; prefer the matching Linux tune menu. Driver/build dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_simpleusb.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="susb tune load">susb tune load</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>load</td><td>Low-level tuning; prefer the matching Linux tune menu. Driver/build dependent. Loads from supported EEPROM. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_simpleusb.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="susb tune save">susb tune save</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>save</td><td>Low-level tuning; prefer the matching Linux tune menu. Driver/build dependent. Persists tuning; EEPROM use depends on interface settings. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_simpleusb.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="susb tune nocap">susb tune nocap</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>no capture</td><td>Low-level tuning; prefer the matching Linux tune menu. Driver/build dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_simpleusb.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="susb tune rxcap">susb tune rxcap</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>RX  capture</td><td>Low-level tuning; prefer the matching Linux tune menu. Driver/build dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_simpleusb.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="susb tune txcap">susb tune txcap</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>TX  capture</td><td>Low-level tuning; prefer the matching Linux tune menu. Driver/build dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_simpleusb.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="radio tune auxvoice">radio tune auxvoice</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>auxvoice</td><td>Low-level tuning; prefer the matching Linux tune menu. Driver/build dependent. Optional level 0–999. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_usbradio.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="radio tune dump">radio tune dump</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>dump</td><td>Low-level tuning; prefer the matching Linux tune menu. Driver/build dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_usbradio.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="radio tune swap">radio tune swap</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>swap</td><td>Low-level tuning; prefer the matching Linux tune menu. Driver/build dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_usbradio.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="radio tune rxnoise">radio tune rxnoise</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>RX noise</td><td>Low-level tuning; prefer the matching Linux tune menu. Driver/build dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_usbradio.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="radio tune rxvoice">radio tune rxvoice</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>RX voice</td><td>Low-level tuning; prefer the matching Linux tune menu. Driver/build dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_usbradio.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="radio tune rxtone">radio tune rxtone</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>RX tone</td><td>Low-level tuning; prefer the matching Linux tune menu. Driver/build dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_usbradio.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="radio tune txvoice">radio tune txvoice</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>TX voice</td><td>Low-level tuning; prefer the matching Linux tune menu. Driver/build dependent. Optional level 0–999. May transmit test audio. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_usbradio.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="radio tune txtone">radio tune txtone</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>TX tone</td><td>Low-level tuning; prefer the matching Linux tune menu. Driver/build dependent. Optional level 0–999. May transmit test audio. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_usbradio.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="radio tune txall">radio tune txall</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>TX all</td><td>Low-level tuning; prefer the matching Linux tune menu. Driver/build dependent. May transmit test audio. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_usbradio.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="radio tune flash">radio tune flash</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>flash</td><td>Low-level tuning; prefer the matching Linux tune menu. Driver/build dependent. May transmit test audio. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_usbradio.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="radio tune rxsquelch">radio tune rxsquelch</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>RX squelch</td><td>Low-level tuning; prefer the matching Linux tune menu. Driver/build dependent. Optional level 0–999. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_usbradio.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="radio tune nocap">radio tune nocap</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>no capture</td><td>Low-level tuning; prefer the matching Linux tune menu. Driver/build dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_usbradio.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="radio tune rxtracecap">radio tune rxtracecap</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>RX trace capture</td><td>Low-level tuning; prefer the matching Linux tune menu. Driver/build dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_usbradio.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="radio tune txtracecap">radio tune txtracecap</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>TX trace capture</td><td>Low-level tuning; prefer the matching Linux tune menu. Driver/build dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_usbradio.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="radio tune rxcap">radio tune rxcap</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>RX  capture</td><td>Low-level tuning; prefer the matching Linux tune menu. Driver/build dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_usbradio.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="radio tune txcap">radio tune txcap</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>TX  capture</td><td>Low-level tuning; prefer the matching Linux tune menu. Driver/build dependent. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_usbradio.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="radio tune save">radio tune save</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>save</td><td>Low-level tuning; prefer the matching Linux tune menu. Driver/build dependent. Persists tuning; EEPROM use depends on interface settings. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_usbradio.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="radio tune load">radio tune load</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>load</td><td>Low-level tuning; prefer the matching Linux tune menu. Driver/build dependent. Loads from supported EEPROM. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_usbradio.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr><tr data-kind="Asterisk"><td><code data-template="radio tune txslimsp">radio tune txslimsp</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>TX slimsp</td><td>Low-level tuning; prefer the matching Linux tune menu. Driver/build dependent. Setpoint 5000–13000. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_usbradio.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Asterisk</span></td></tr></tbody></table></div></section><section id="linux-allstarlink" class="command-section" data-group="Linux · AllStarLink"><h2>Linux · AllStarLink</h2><div class="table-wrap"><table><thead><tr><th scope="col">Command / method</th><th scope="col">Purpose</th><th scope="col">Details</th><th scope="col">Use in</th></tr></thead><tbody><tr data-kind="Linux"><td><code data-template="sudo asterisk -rvvv">sudo asterisk -rvvv</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Open the Asterisk console</td><td>Type exit to detach; the daemon keeps running. <a class="source" href="https://allstarlink.github.io/basics/commands/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="sudo asterisk -rx &quot;core show help rpt&quot;">sudo asterisk -rx &quot;core show help rpt&quot;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>List installed repeater commands</td><td>Use this build-specific list to verify source-reference entries. <a class="source" href="https://allstarlink.github.io/basics/commands/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="sudo asterisk -rx &quot;core show help susb&quot;">sudo asterisk -rx &quot;core show help susb&quot;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>List installed SimpleUSB commands</td><td>Requires loaded chan_simpleusb. <a class="source" href="https://allstarlink.github.io/basics/commands/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="sudo asterisk -rx &quot;core show help radio&quot;">sudo asterisk -rx &quot;core show help radio&quot;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>List installed USBRadio commands</td><td>Requires loaded chan_usbradio. <a class="source" href="https://allstarlink.github.io/basics/commands/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="sudo asterisk -rx &quot;core show help echolink&quot;">sudo asterisk -rx &quot;core show help echolink&quot;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>List installed EchoLink commands</td><td>Requires loaded EchoLink driver. <a class="source" href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_echolink.c" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="sudo asterisk -rx &quot;core show help rpt cmd&quot;">sudo asterisk -rx &quot;core show help rpt cmd&quot;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Show command syntax</td><td>Help for a particular installed command. <a class="source" href="https://github.com/AllStarLink/app_rpt/tree/master/apps/app_rpt" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="sudo asterisk -rx &quot;rpt cmd &lt;LOCAL&gt; ilink 3 &lt;REMOTE&gt;&quot;">sudo asterisk -rx &quot;rpt cmd &lt;LOCAL&gt; ilink 3 &lt;REMOTE&gt;&quot;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Connect from Linux</td><td>Direct function-method call; bypasses keypad mapping. <a class="source" href="https://github.com/AllStarLink/app_rpt/tree/master/apps/app_rpt" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="sudo asterisk -rx &quot;rpt cmd &lt;LOCAL&gt; ilink 1 &lt;REMOTE&gt;&quot;">sudo asterisk -rx &quot;rpt cmd &lt;LOCAL&gt; ilink 1 &lt;REMOTE&gt;&quot;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Disconnect from Linux</td><td>Direct function-method call. <a class="source" href="https://github.com/AllStarLink/app_rpt/tree/master/apps/app_rpt" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="sudo asterisk -rx &quot;rpt cmd &lt;LOCAL&gt; ilink 6&quot;">sudo asterisk -rx &quot;rpt cmd &lt;LOCAL&gt; ilink 6&quot;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Disconnect all from Linux</td><td>Includes persistent links. <a class="source" href="https://github.com/AllStarLink/app_rpt/tree/master/apps/app_rpt" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="sudo asterisk -rx &quot;rpt cmd &lt;LOCAL&gt; status 12&quot;">sudo asterisk -rx &quot;rpt cmd &lt;LOCAL&gt; status 12&quot;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Announce local time from Linux</td><td>Direct function-method call. <a class="source" href="https://github.com/AllStarLink/app_rpt/tree/master/apps/app_rpt" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="sudo asterisk -rx &quot;rpt fun &lt;LOCAL&gt; *3&lt;REMOTE&gt;&quot;">sudo asterisk -rx &quot;rpt fun &lt;LOCAL&gt; *3&lt;REMOTE&gt;&quot;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Inject connect DTMF</td><td>Uses the active functions mapping. <a class="source" href="https://github.com/AllStarLink/app_rpt/tree/master/apps/app_rpt" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="sudo asl-menu">sudo asl-menu</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>ASL3 configuration menu</td><td>ASL3 configuration utility. <a class="source" href="https://allstarlink.github.io/user-guide/asl-cmds-tools/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="asl-show-version">asl-show-version</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Installed ASL package versions</td><td>ASL3 utility. <a class="source" href="https://allstarlink.github.io/user-guide/asl-cmds-tools/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="sudo simpleusb-tune-menu">sudo simpleusb-tune-menu</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Tune SimpleUSB audio and signalling</td><td>Linux command; may produce RF during tests. <a class="source" href="https://allstarlink.github.io/basics/commands/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="sudo radio-tune-menu">sudo radio-tune-menu</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Tune USBRadio audio and signalling</td><td>Linux command; may produce RF during tests. <a class="source" href="https://allstarlink.github.io/basics/commands/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="asl-node-lookup --help">asl-node-lookup --help</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Node-resolution helper usage</td><td>ASL3; inspect help for the installed arguments. <a class="source" href="https://allstarlink.github.io/user-guide/asl-cmds-tools/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="asl-find-sound --help">asl-find-sound --help</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Find supported audio interfaces</td><td>ASL3. <a class="source" href="https://allstarlink.github.io/user-guide/asl-cmds-tools/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="asl-say --help">asl-say --help</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Speech helper usage</td><td>Actual speech operations can transmit. <a class="source" href="https://allstarlink.github.io/user-guide/asl-cmds-tools/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="asl-play-arn --help">asl-play-arn --help</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Newsline helper usage</td><td>Playback can transmit. <a class="source" href="https://allstarlink.github.io/user-guide/asl-cmds-tools/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="asl-tts --help">asl-tts --help</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Text-to-speech usage</td><td>Requires the optional package. <a class="source" href="https://allstarlink.github.io/user-guide/asl-cmds-tools/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="asl-repo-switch --help">asl-repo-switch --help</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Release-stream helper usage</td><td>Changing streams changes upgrade behavior. <a class="source" href="https://allstarlink.github.io/user-guide/asl-cmds-tools/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="asl3-update-nodelist --help">asl3-update-nodelist --help</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Node dictionary helper usage</td><td>ASL3; availability depends on installed package. <a class="source" href="https://allstarlink.github.io/user-guide/asl-cmds-tools/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="asl3-update-astdb --help">asl3-update-astdb --help</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Legacy callsign database helper usage</td><td>ASL3; availability depends on installed package. <a class="source" href="https://allstarlink.github.io/user-guide/asl-cmds-tools/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="allmon3-passwd --help">allmon3-passwd --help</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Allmon3 user-management usage</td><td>Requires Allmon3. <a class="source" href="https://allstarlink.github.io/user-guide/asl-cmds-tools/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="sudo asterisk -rx &quot;core set debug 5 app_rpt&quot;">sudo asterisk -rx &quot;core set debug 5 app_rpt&quot;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Enable repeater debug</td><td>Temporarily increases logging. <a class="source" href="https://allstarlink.github.io/basics/commands/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="sudo asterisk -rx &quot;core set debug 0 app_rpt&quot;">sudo asterisk -rx &quot;core set debug 0 app_rpt&quot;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Disable repeater debug</td><td>Restores quiet logging for this module. <a class="source" href="https://allstarlink.github.io/basics/commands/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="sudo asterisk -rx &quot;core set debug 3 chan_simpleusb&quot;">sudo asterisk -rx &quot;core set debug 3 chan_simpleusb&quot;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Enable SimpleUSB debug</td><td>Driver must be loaded. <a class="source" href="https://allstarlink.github.io/basics/commands/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="sudo asterisk -rx &quot;core set debug 3 chan_usbradio&quot;">sudo asterisk -rx &quot;core set debug 3 chan_usbradio&quot;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Enable USBRadio debug</td><td>Driver must be loaded. <a class="source" href="https://allstarlink.github.io/basics/commands/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="sudo asterisk -rx &quot;iax2 show registry&quot;">sudo asterisk -rx &quot;iax2 show registry&quot;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Legacy IAX registration status</td><td>For IAX registrations; HTTP uses rpt show registrations. <a class="source" href="https://allstarlink.github.io/basics/commands/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr></tbody></table></div></section><section id="shari-programming" class="command-section" data-group="SHARI · programming"><h2>SHARI · programming</h2><div class="table-wrap"><table><thead><tr><th scope="col">Command / method</th><th scope="col">Purpose</th><th scope="col">Details</th><th scope="col">Use in</th></tr></thead><tbody><tr data-kind="Linux"><td><code data-template="sudo sa818-menu">sudo sa818-menu</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Program SHARI on ASL3</td><td>Menu writes settings on normal exit; Esc cancels. Select the correct serial interface. <a class="source" href="https://allstarlink.github.io/adv-topics/sa818modules/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="sa818 -h">sa818 -h</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>SA818 tool usage</td><td>ASL3 CLI; use sudo when accessing the serial device. <a class="source" href="https://allstarlink.github.io/mans/sa818/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="sa818 radio -h">sa818 radio -h</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Frequency and tone option help</td><td>Shows radio programming options. <a class="source" href="https://allstarlink.github.io/mans/sa818/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="sa818 volume -h">sa818 volume -h</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Volume option help</td><td>Shows volume programming options. <a class="source" href="https://allstarlink.github.io/mans/sa818/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="sa818 filters -h">sa818 filters -h</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Filter option help</td><td>filter and filters are aliases. <a class="source" href="https://allstarlink.github.io/mans/sa818/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="sa818 version -h">sa818 version -h</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Firmware query help</td><td>Version query support depends on firmware. <a class="source" href="https://allstarlink.github.io/mans/sa818/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="sudo sa818 --port &lt;PORT&gt; version">sudo sa818 --port &lt;PORT&gt; version</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Read RF-module firmware version</td><td>Replace &lt;PORT&gt;, e.g. /dev/serial0 or /dev/ttyUSB0. <a class="source" href="https://allstarlink.github.io/mans/sa818/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="sudo sa818 --port &lt;PORT&gt; radio --frequency &lt;RX_MHZ&gt; --offset 0 --bw 1 --squelch 4 --ctcss &lt;TONE_HZ&gt;">sudo sa818 --port &lt;PORT&gt; radio --frequency &lt;RX_MHZ&gt; --offset 0 --bw 1 --squelch 4 --ctcss &lt;TONE_HZ&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Program a simplex channel</td><td>Writes settings. Replace every placeholder. Tone is in Hz, not the module index. <a class="source" href="https://allstarlink.github.io/mans/sa818/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="sudo sa818 --port &lt;PORT&gt; volume --level &lt;1-8&gt;">sudo sa818 --port &lt;PORT&gt; volume --level &lt;1-8&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Set module audio output</td><td>Changes the module-to-soundcard audio level. <a class="source" href="https://allstarlink.github.io/mans/sa818/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="sudo sa818 --port &lt;PORT&gt; filters --emphasis disable --highpass disable --lowpass disable">sudo sa818 --port &lt;PORT&gt; filters --emphasis disable --highpass disable --lowpass disable</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Set module audio filters</td><td>Example filter choices; validate against your SHARI model and audio path. <a class="source" href="https://allstarlink.github.io/mans/sa818/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Option"><td><code data-template="--port &lt;PORT&gt;">--port &lt;PORT&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Choose serial device</td><td>Global sa818 option, before its subcommand. <a class="source" href="https://allstarlink.github.io/mans/sa818/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Option</span></td></tr><tr data-kind="Option"><td><code data-template="--speed &lt;BAUD&gt;">--speed &lt;BAUD&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Choose serial speed</td><td>Global option; usual default 9600. <a class="source" href="https://allstarlink.github.io/mans/sa818/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Option</span></td></tr><tr data-kind="Option"><td><code data-template="--debug">--debug</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Enable sa818 diagnostic logging</td><td>Global option. <a class="source" href="https://allstarlink.github.io/mans/sa818/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Option</span></td></tr><tr data-kind="Option"><td><code data-template="radio --bw &lt;0|1&gt;">radio --bw &lt;0|1&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Set RF bandwidth</td><td>0=12.5 kHz; 1=25 kHz. <a class="source" href="https://allstarlink.github.io/mans/sa818/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Option</span></td></tr><tr data-kind="Option"><td><code data-template="radio --frequency &lt;MHz&gt;">radio --frequency &lt;MHz&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Set receive frequency</td><td>Required radio parameter; choose a valid amateur simplex frequency for your band plan. <a class="source" href="https://allstarlink.github.io/mans/sa818/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Option</span></td></tr><tr data-kind="Option"><td><code data-template="radio --offset &lt;MHz&gt;">radio --offset &lt;MHz&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Set TX offset</td><td>0=simplex; signed offset relative to receive frequency. <a class="source" href="https://allstarlink.github.io/mans/sa818/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Option</span></td></tr><tr data-kind="Option"><td><code data-template="radio --squelch &lt;0-8&gt;">radio --squelch &lt;0-8&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Set squelch threshold</td><td>0=open; higher settings tighten squelch. <a class="source" href="https://allstarlink.github.io/mans/sa818/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Option</span></td></tr><tr data-kind="Option"><td><code data-template="radio --ctcss &lt;TX_Hz&gt;[,&lt;RX_Hz&gt;]">radio --ctcss &lt;TX_Hz&gt;[,&lt;RX_Hz&gt;]</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Set CTCSS tones</td><td>One value sets both; mutually exclusive with DCS. <a class="source" href="https://allstarlink.github.io/mans/sa818/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Option</span></td></tr><tr data-kind="Option"><td><code data-template="radio --dcs &lt;TX_codeN/I&gt;[,&lt;RX_codeN/I&gt;]">radio --dcs &lt;TX_codeN/I&gt;[,&lt;RX_codeN/I&gt;]</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Set DCS codes</td><td>N=normal, I=inverted; mutually exclusive with CTCSS. <a class="source" href="https://allstarlink.github.io/mans/sa818/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Option</span></td></tr><tr data-kind="Option"><td><code data-template="radio --tail &lt;open|close&gt;">radio --tail &lt;open|close&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Set CTCSS reverse burst</td><td>Check installed help; menu and raw protocol naming differ. <a class="source" href="https://allstarlink.github.io/mans/sa818/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Option</span></td></tr><tr data-kind="Option"><td><code data-template="volume --level &lt;1-8&gt;">volume --level &lt;1-8&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Set audio output level</td><td>Volume subcommand option. <a class="source" href="https://allstarlink.github.io/mans/sa818/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Option</span></td></tr><tr data-kind="Option"><td><code data-template="filters --emphasis &lt;enable|disable&gt;">filters --emphasis &lt;enable|disable&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Set pre/de-emphasis</td><td>Both directions controlled together. <a class="source" href="https://allstarlink.github.io/mans/sa818/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Option</span></td></tr><tr data-kind="Option"><td><code data-template="filters --highpass &lt;enable|disable&gt;">filters --highpass &lt;enable|disable&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Set high-pass filter</td><td>Module filter; separate from the USB driver filters. <a class="source" href="https://allstarlink.github.io/mans/sa818/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Option</span></td></tr><tr data-kind="Option"><td><code data-template="filters --lowpass &lt;enable|disable&gt;">filters --lowpass &lt;enable|disable&gt;</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Set low-pass filter</td><td>Module filter; separate from the USB driver filters. <a class="source" href="https://allstarlink.github.io/mans/sa818/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Option</span></td></tr><tr data-kind="Linux"><td><code data-template="command -v sa818-menu sa818 SA818-prog 818-prog">command -v sa818-menu sa818 SA818-prog 818-prog</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Find installed programming utilities</td><td>Missing tools are omitted. <a class="source" href="https://allstarlink.github.io/adv-topics/sa818modules/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr><tr data-kind="Linux"><td><code data-template="ls -l /dev/serial0 /dev/ttyUSB* /dev/serial/by-id/">ls -l /dev/serial0 /dev/ttyUSB* /dev/serial/by-id/</code><button class="copy" type="button" aria-label="Copy command">Copy</button></td><td>Inspect serial interfaces</td><td>Some paths may not exist. USB serial names can change. <a class="source" href="https://allstarlink.github.io/adv-topics/sa818modules/" target="_blank" rel="noopener noreferrer">Source</a></td><td><span class="badge">Linux</span></td></tr></tbody></table></div></section></div>

<section id="verify" class="panel"><h2 style="margin-top:0">Verify the active mapping</h2><p>On the node, inspect <code>/etc/asterisk/rpt.conf</code>. Find your node stanza, then follow its <code>functions=</code> reference. Receiver, linked-node and phone access can use different stanzas: <code>functions=</code>, <code>link_functions=</code>, <code>phone_functions=</code> and <code>dphone_functions=</code>. Follow template inheritance and <code>#include</code> files as well. Do not publish the configuration: it can contain credentials or privileged access codes.</p><p>Use your installed help to verify command support. Saved programmer menu values do not establish the live module state.</p><details><summary>Operator examples and troubleshooting</summary><pre>Radio connect:           *3&lt;REMOTE&gt;
Radio disconnect:        *1&lt;REMOTE&gt;
Local link status:       *70
Leave remote commands:   #

Linux connect (direct):
sudo asterisk -rx "rpt cmd &lt;LOCAL&gt; ilink 3 &lt;REMOTE&gt;"

Linux disconnect all (direct):
sudo asterisk -rx "rpt cmd &lt;LOCAL&gt; ilink 6"

Find this build's commands:
sudo asterisk -rx "core show help rpt"
sudo asterisk -rx "core show help susb"
sudo asterisk -rx "core show help radio"</pre><p>If DTMF fails: confirm the receiver hears your radio, frequencies and tones match, the active driver sees COS/CTCSS, and the function mapping is enabled for your command source. Avoid overlapping access prefixes: a shorter match can consume the digits before a longer command can match.</p></details></section>
<section id="sources" class="panel"><h2 style="margin-top:0">Primary sources</h2><ul class="source-list"><li><a href="https://allstarlink.github.io/basics/standardcommands/" target="_blank" rel="noopener noreferrer">ASL standard DTMF codes</a></li><li><a href="https://github.com/AllStarLink/app_rpt/tree/master/apps/app_rpt" target="_blank" rel="noopener noreferrer">app_rpt source and command dispatchers</a></li><li><a href="https://github.com/AllStarLink/app_rpt/blob/master/configs/rpt/rpt.conf" target="_blank" rel="noopener noreferrer">ASL sample rpt.conf</a></li><li><a href="https://allstarlink.github.io/user-guide/asl-cmds-tools/" target="_blank" rel="noopener noreferrer">ASL3 utilities</a></li><li><a href="https://allstarlink.github.io/basics/commands/" target="_blank" rel="noopener noreferrer">ASL3 command changes</a></li><li><a href="https://allstarlink.github.io/mans/sa818/" target="_blank" rel="noopener noreferrer">ASL sa818 manual</a></li><li><a href="https://allstarlink.github.io/adv-topics/sa818modules/" target="_blank" rel="noopener noreferrer">ASL SA818 module guide</a></li><li><a href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_simpleusb.c" target="_blank" rel="noopener noreferrer">SimpleUSB driver source</a></li><li><a href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_usbradio.c" target="_blank" rel="noopener noreferrer">USBRadio driver source</a></li><li><a href="https://github.com/AllStarLink/app_rpt/blob/master/channels/chan_echolink.c" target="_blank" rel="noopener noreferrer">EchoLink driver source</a></li><li><a href="https://networkmanager.dev/docs/api/latest/nmcli.html" target="_blank" rel="noopener noreferrer">NetworkManager nmcli manual</a></li><li><a href="https://networkmanager.dev/docs/api/latest/nmtui.html" target="_blank" rel="noopener noreferrer">NetworkManager nmtui manual</a></li></ul><p>Commands were checked against the public documentation and AllStarLink master source on November 1, 2026. Upstream master can contain features ahead of packaged releases.</p></section>
<footer>Generated 2026-11-03 02:05 UTC. This is a static reference, not a control panel. Custom aliases such as con/dis/kick exist only if separately defined by the node administrator.</footer>
</main><div id="toast" role="status" hidden></div>
<script>
(()=>{'use strict';const $=id=>document.getElementById(id);
let timer;function toast(text){$('toast').textContent=text;$('toast').hidden=false;clearTimeout(timer);timer=setTimeout(()=>$('toast').hidden=true,2200);}
document.addEventListener('click',async event=>{const button=event.target.closest('.copy');if(!button)return;const text=button.parentElement.querySelector('code').textContent;try{if(navigator.clipboard&&window.isSecureContext)await navigator.clipboard.writeText(text);else{const area=document.createElement('textarea');area.value=text;area.style.position='fixed';area.style.opacity='0';document.body.appendChild(area);area.select();const ok=document.execCommand('copy');area.remove();if(!ok)throw new Error('clipboard');}toast('Copied');}catch{toast('Select the command and use Ctrl+C');}});})();
</script></body></html>
ASL3_CHEAT_SHEET_EOF

# Serve the cheat sheet at reference/ through the web server's index.html handling.
# Keep cs.html available for existing bookmarks.
cp "$WEB_ROOT/cs.html" "$WEB_ROOT/reference/index.html"
chmod 755 "$WEB_ROOT/reference"

chmod 644 "$WEB_ROOT/index.html" "$WEB_ROOT/css/cover.css" "$WEB_ROOT/js/index.js" "$WEB_ROOT/cs.html" "$WEB_ROOT/reference/index.html"

echo
echo "Dashboard files written to $WEB_ROOT:"
echo "  $WEB_ROOT/index.html"
echo "  $WEB_ROOT/css/cover.css"
echo "  $WEB_ROOT/js/index.js"
echo "  $WEB_ROOT/img/dashboard-logo.png"
echo "  $WEB_ROOT/cs.html"
echo "  $WEB_ROOT/reference/index.html (Cheat Sheet link: /asl3/reference/)"
echo
echo "Dashboard URL: / (appliance assets and reference: /asl3/)"
echo "Do a hard refresh in your browser (Ctrl+Shift+R) to load the new CSS."

# Brand the administration tools after the web files and backups are complete.
THEME_FAILURE=false
if $SKIP_COCKPIT; then
    echo "Cockpit branding skipped (--skip-cockpit)."
elif [[ ! -d "${DESTDIR:-}/usr/share/cockpit" ]]; then
    echo "Cockpit is not installed; dashboard installation is complete."
else
    echo
    echo "Applying matching Cockpit branding..."
    if ! apply_cockpit_branding "${COCKPIT_ARGS[@]}"; then
        echo "Dashboard installation completed, but Cockpit branding failed. Review the error above." >&2
        THEME_FAILURE=true
    fi
fi

if $SKIP_WEBUI; then
    echo "ASL Web UI branding skipped (--skip-webui)."
elif [[ ! -d "${DESTDIR:-}/usr/share/asl-web-ui" ]]; then
    echo "ASL Web UI is not installed; its branding was skipped."
else
    echo
    echo "Applying matching ASL Web UI branding..."
    if ! apply_webui_branding; then
        echo "ASL Web UI branding failed; review the error above. The installer refuses unrecognized frontend layouts." >&2
        THEME_FAILURE=true
    fi
fi
if $SKIP_ALLMON; then
    echo "Allmon3 branding skipped (--skip-allmon)."
elif [[ ! -d "${DESTDIR:-}/usr/share/allmon3" ]]; then
    echo "Allmon3 is not installed; its branding was skipped."
else
    echo
    echo "Applying matching Allmon3 branding..."
    if ! { apply_allmon_branding "${COCKPIT_ARGS[@]}" && apply_allmon_interface "${COCKPIT_ARGS[@]}"; }; then
        echo "Allmon3 branding failed; review the error above." >&2
        THEME_FAILURE=true
    fi
fi
if $THEME_FAILURE; then
    exit 1
fi
