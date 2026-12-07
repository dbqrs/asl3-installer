#!/usr/bin/env bash
# ASL3 dashboard and interface customizations for Debian 13
# Allmon3 interface version 1.7; checked against allmon3 1.11-1.deb13.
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
Allmon3 interface version 1.7; checked against allmon3 1.11-1.deb13.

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
if hashlib.sha256(_bundle).hexdigest() != 'eaf5f04f554e452eef07f49ec72a64b9d338568993808c92919ae5085a343979':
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
