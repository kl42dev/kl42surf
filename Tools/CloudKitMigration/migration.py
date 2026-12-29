#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 WSurf Agency
# SPDX-License-Identifier: MIT

"""Offline fixtures for the WSurf 0.2.9 transfer tests. No installed-app or CloudKit access."""

import base64
import hashlib
import json
import os
from pathlib import Path
import plistlib
import sqlite3
import sys
import tempfile
import uuid

SHARED = ('shared-profiles', 'shared-spaces', 'shared-pins')
ROUTER = 'iCloudSync.json'
CATALOG = 'iCloudSharedSpaces.json'
SETTINGS = 'iCloudMacSettings.json'
MARKER = 'iCloudEnvironment'
DATABASE = 'Credentials.sync'


class Pause(Exception):
    pass


def require(condition, reason):
    if not condition:
        raise Pause(reason)


def pairs(rows):
    require(isinstance(rows, list) and len(rows) % 2 == 0, 'Invalid checkpoint')
    return zip(rows[::2], rows[1::2])


def decode(data):
    return base64.b64decode(data, validate=True)


def tag(fields):
    # Compare only. CKRecord.encodeSystemFields is opaque. Never synthesize or
    # edit the archive. A new archive layout requires a new reviewed transfer.
    obj = plistlib.loads(fields)
    value = obj['$objects'][obj['$top']['ETag'].data]
    require(isinstance(value, str) and value, 'Invalid change tag')
    return value


def file_bytes(path):
    require(path.is_file() and not path.is_symlink() and path.stat().st_uid == os.getuid(), 'Untrusted source path')
    return path.read_bytes()


def atomic(path, data):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as handle:
        handle.write(data)
        handle.flush()
        os.fsync(handle.fileno())
    try:
        os.replace(handle.name, path)
    finally:
        Path(handle.name).unlink(missing_ok=True)


def read_vault(path, owner):
    require(path.is_file() and not path.is_symlink() and path.stat().st_uid == os.getuid(), 'Invalid sync file')
    require(not any(path.parent.glob(DATABASE + '-*')), 'Vault checkpoint has an active journal')
    db = sqlite3.connect(path.as_uri() + '?mode=ro&immutable=1', uri=True)
    try:
        require(db.execute('pragma quick_check').fetchall() == [('ok',)], 'Damaged vault checkpoint')
        rows = db.execute('''select vaultID from vault where enabled=1 and status='active' and consentUser=?
            and dirty=0 and needsFetch=0 and rereadOwed=0 and instanceID is null and uploadedMark is not null
            and pendingVaultPayload is null and serverVault is not null''', (owner,)).fetchall()
        require(len(rows) == 1 and db.execute('select count(*) from vault').fetchone()[0] == 1, 'Expected one settled legacy vault')
        for table in ('outbox', 'assetReceipt'):
            require(not db.execute('select 1 from ' + table + ' limit 1').fetchone(), 'Pending uploads or asset receipts')
        require(not db.execute('select 1 from base where pendingAssetCheck is not null or assetCheckEnvelope is not null').fetchone(),
                'Pending attachment check')
        vid = rows[0][0]
        names = {name: tag(fields) for name, fields in db.execute('select name,systemFields from record where vaultID=?', (vid,))}
        require('vault' in names and len(names) == db.execute('select count(*) from record').fetchone()[0], 'Missing vault records')
        for table in ('base', 'inbox', 'conflict'):
            require(all(v == vid and name.upper() in names for v, name in db.execute('select vaultID, accountID from ' + table)),
                    'Unlinked vault state')
        return 'v-' + str(uuid.UUID(path.parent.name)).upper() + '-' + str(uuid.UUID(vid)).upper(), names
    finally:
        db.close()


class Local:
    def __init__(self, root):
        self.root = root
        permitted = {ROUTER, CATALOG, SETTINGS}
        require({p.name for p in root.iterdir() if p.name.lower().startswith('icloud')} == permitted,
                'Unexpected sync state, interrupted action, or transfer already completed')
        self.original = {name: file_bytes(root / name) for name in (ROUTER, CATALOG, SETTINGS, 'profiles.json')}
        self.router, self.shared, self.settings, profiles = map(json.loads, self.original.values())
        self.catalog = self.shared['catalog']
        self.owner = self.catalog['user']
        vaults = self.router['vaults']
        require(self.owner and self.owner == self.settings['account'] == vaults['accountUser'], 'Mixed ownership')
        events = self.router.get('tabAccountEvents', {})
        require(not self.router.get('tabRemoval') and not events.get('pending') and all(
            d['change'].get('signIn', {}).get('user') == self.owner for d in events.get('deferred', [])), 'Account transition')
        require(not profiles.get('pendingErasures') and not profiles.get('vaultRemovals') and
                not any(profiles.get('cloud', {}).values()), 'Pending profile actions or non-legacy instances')
        require(not self.shared.get('pausedLinks') and not self.catalog.get('pausedAccounts') and not self.catalog['pending'],
                'Shared edits still pending or paused')
        require(not self.settings.get('optOuts'), 'Settings opt-outs pending')
        self.channels = self.settings['channels']
        self.zones = {key: {} for key in SHARED}
        for zone, channel in self.channels.items():
            expected = 'mac-prefs-' + channel['category'] + ('-' + channel['cloudProfileID'] if channel.get('cloudProfileID') else '')
            require(zone == expected and channel['fetched'] and not channel.get('checkingDeletion') and
                    channel.get('awaitingAccountConfirmation') is False, 'Unconfirmed settings')
            require(not any(r.get('conflict') or r.get('pending') or r.get('inFlight') for r in channel['records'].values()),
                    'Settings changes pending')
            self.zones[zone] = {}
        require(not (root / DATABASE).exists() and not (root / 'Profiles').is_symlink(), 'Unsupported vault layout')
        paths = list((root / 'Profiles').glob('*/' + DATABASE))
        require(len(paths) == 1 and not paths[0].parent.is_symlink(), 'Expected one named vault checkpoint')
        self.path = paths[0]
        self.zone, self.tags = read_vault(self.path, self.owner)
        require(set(vaults['remote']) == {self.zone}, 'Vault catalog differs from consent')
        self.zones[self.zone] = {}
        self.recovered = self.preserve_alternatives()
        self.protected = {'vaults-' + str(uuid.UUID(self.path.parent.name)).upper()}
        for _, link in pairs(self.shared['links']):
            if link.get('profile'):
                self.protected.add('shared-' + str(uuid.UUID(link['profile'])).upper())
        for _, row in pairs(self.catalog['remote']):
            item = row['item']
            if not item['removed']:
                self.protected.add('shared-' + str(uuid.UUID(item['profileID'])).upper())
        for channel in self.channels.values():
            if channel.get('cloudProfileID'):
                self.protected.add('shared-' + str(uuid.UUID(channel['cloudProfileID'])).upper())

    def preserve_alternatives(self):
        # A local window may not have applied the cloud close yet. The first
        # baseline will close that slot. Keep its last version in the existing
        # review queue, never as a pending upload or as an automatically opened tab.
        remote = {key['name']: row['item'] for key, row in pairs(self.catalog['remote'])
                  if key['zone'] == 'shared-spaces'}
        held = {key['name']: row for key, row in pairs(self.catalog['conflicts']) if key['zone'] == 'shared-spaces'}
        added = 0
        for profile, link in pairs(self.shared['links']):
            for _, slot in pairs(link.get('slots', [])):
                last = slot.get('last')
                if not last or last['removed'] or last['kind'] != 'tab':
                    continue
                name = slot['cloudID']
                other = remote.get(name)
                require(other and last['id'] == name and last['profileID'] == link['profile'] == other['profileID'],
                        'Missing or mismatched local tab mapping')
                if last == other:
                    continue
                if name in held:
                    require(held[name]['profile'] == profile and held[name]['item'] == last, 'A third tab version needs review')
                    continue
                require(other['removed'], 'Unresolved local tab change')
                edit = dict(profile=profile, item=last, base=other)
                held[name] = edit
                self.catalog['conflicts'].extend([dict(zone='shared-spaces', name=name), edit])
                added += 1
        return added

    def select(self, source):
        require(source.keys() == self.zones.keys(), 'Incomplete Development read')
        selected = {name: {} for name in self.zones}
        for key, row in pairs(self.catalog['remote']):
            zone, name = key['zone'], key['name']
            entry = source[zone]['values'].get(name)
            item = row['item']
            require(name == item['id'] and zone in SHARED, 'Unrecognized catalog row')
            if not entry:
                require(item['removed'], 'Development lacks a live catalog record')
                continue
            cloud = json.loads(decode(entry['payload']))
            cloud.pop('receipt', None)
            require(cloud == item, 'Reconcile changed Development rows first')
            if not item['removed']:
                selected[zone][name] = entry
        for zone in SHARED:
            for name, entry in source[zone]['values'].items():
                require(name in selected[zone] or json.loads(decode(entry['payload']))['removed'], 'Extra live record in Development')
        for zone, channel in self.channels.items():
            remote = source[zone]['values']
            for key, row in channel['records'].items():
                name = hashlib.sha256(key.encode()).hexdigest()
                if not row.get('server'):
                    require(name not in remote, 'Unobserved setting')
                    continue
                require(name in remote, 'Missing setting')
                setting = json.loads(decode(remote[name]['payload']))
                setting.pop('enrollment', None)
                require(setting == row['server'], 'Settings differ')
                selected[zone][name] = remote[name]
            require(remote == selected[zone], 'Extra Development settings')
        vault = source[self.zone]
        require(vault['values'].keys() == self.tags.keys(), 'Different vault inventory')
        require(all(tag(decode(vault['fields'][name])) == old for name, old in self.tags.items()), 'Vault changed since local fetch')
        require(json.loads(decode(vault['values']['vault']['payload'])) == self.router['vaults']['remote'][self.zone]['payload'],
                'Vault header changed')
        selected[self.zone] = vault['values']
        return selected

    def rebind(self, destination, selected):
        require(set(destination) == set(selected) and all(v['values'] == selected[z] and v['fields'].keys() == selected[z].keys()
                                                        for z, v in destination.items()), 'Production readback differs')
        require(all(file_bytes(self.root / name) == data for name, data in self.original.items()), 'Local metadata changed')
        require(read_vault(self.path, self.owner) == (self.zone, self.tags), 'Vault changed during migration')
        for key, row in pairs(self.catalog['remote']):
            row.pop('fields', None)
            if not row['item']['removed']:
                row['fields'] = destination[key['zone']]['fields'][key['name']]
        for zone, channel in self.channels.items():
            for key, row in channel['records'].items():
                row.pop('fields', None)
                row.pop('modified', None)
                if row.get('server'):
                    row['fields'] = destination[zone]['fields'][hashlib.sha256(key.encode()).hexdigest()]
        self.router.pop('engineState', None)
        self.router['tabAccountEvents'] = {'deferred': []}
        # Only the CKRecord caches change. All vault versions, encrypted entries,
        # inbox, conflict rows, wrappers and local unlock methods stay in place.
        db = sqlite3.connect(self.path.as_uri() + '?mode=rw', uri=True)
        try:
            with db:
                db.execute('BEGIN IMMEDIATE')
                for name, fields in destination[self.zone]['fields'].items():
                    require(db.execute('update record set systemFields=? where name=?', (decode(fields), name)).rowcount == 1,
                            'Changed vault mapping')
                for name, value in [(CATALOG, self.shared), (SETTINGS, self.settings), (ROUTER, self.router)]:
                    atomic(self.root / name, json.dumps(value, separators=(',', ':')).encode())
        finally:
            db.close()
        # If interrupted before this point the environment guard refuses both stores.
        atomic(self.root / MARKER, b'Production')


def transfer(local, invoke, action, nonce, approved):
    source = invoke('read', local.owner, local.zones)
    selected = local.select(source)
    snapshot = json.dumps([nonce, local.owner, selected], sort_keys=True, separators=(',', ':')).encode()
    review = hashlib.sha256(snapshot).hexdigest()
    if action != 'plan':
        require(review == approved, 'The approved snapshot changed. Compare both Macs again.')
    target = invoke('verify' if action == 'bind' else action, local.owner, selected)
    require(selected.keys() == target.keys(), 'Unexpected Production zones')
    for zone, result in target.items():
        require(all(selected[zone].get(name) == row for name, row in result['values'].items()), 'Production contains different data')
        if action != 'plan':
            require(result['values'] == selected[zone], 'Incomplete Production copy')
    if action == 'bind':
        local.rebind(target, selected)
    return dict(action=action, snapshot=review, zones=len(selected), records=sum(map(len, selected.values())),
                vaultRecords=len(selected[local.zone]), existing=sum(len(x['values']) for x in target.values()),
                reviewItems=len(local.catalog['conflicts']) // 2, recovered=local.recovered)


if __name__ == '__main__':
    sys.exit('This WSurf transfer is archived. See docs/manual-migration.md for kl42 Surf.')
