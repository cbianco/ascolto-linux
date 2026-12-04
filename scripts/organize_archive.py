#!/usr/bin/env python3
"""Explicit, backed-up archive reorganization. Quit Ascolto before applying."""
import argparse
from contextlib import closing
from dataclasses import dataclass
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import socket
import sqlite3

from ascolto_database import Database, DatabaseError, _IMAGE_LINE
from ascolto_files import atomic_text


@dataclass(frozen=True)
class ArchiveCopy:
    kind: str
    identifier: int
    session: int
    source: Path
    target: Path
    owned: bool


def digest(path):
    value = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            value.update(block)
    return value.hexdigest()


def organize(config, apply=False):
    config = Path(config).expanduser().resolve()
    database_path = config.with_name('ascolto.sqlite3')
    with Database(database_path) as db:
        root = Path(db.settings()['output_dir']).expanduser().resolve()
        if not root.is_dir() or root in (Path('/'), Path.home()):
            raise DatabaseError('Choose a dedicated archive directory first')
        if db.connection.execute("SELECT 1 FROM sessions WHERE state IN ('recording','paused','stopping') LIMIT 1").fetchone() or db.connection.execute("SELECT 1 FROM recap_jobs WHERE status IN ('queued','validating','running') LIMIT 1").fetchone() or db.connection.execute("SELECT 1 FROM native_transcription_jobs WHERE state IN ('recording','queued','running') LIMIT 1").fetchone():
            raise DatabaseError('Finish recording and local or cloud jobs before reorganizing')
        if apply:
            address = db.settings()['control_socket'] or f'/tmp/ascolto-{os.getuid()}.sock'
            with socket.socket(socket.AF_UNIX) as probe:
                probe.settimeout(1)
                try:
                    probe.connect(address)
                except (FileNotFoundError, ConnectionRefusedError):
                    pass
                else:
                    raise DatabaseError('Quit Ascolto before reorganizing its archive')
        plan, calls, missing = [], {}, []
        image_links, transcripts = {}, {}
        for session in db.connection.execute('SELECT * FROM sessions ORDER BY id'):
            rows = list(db.connection.execute("SELECT a.*,j.phase FROM artifacts a LEFT JOIN recap_jobs j ON j.id=a.recap_job_id WHERE a.session_id=? AND a.state='ready' ORDER BY a.id", (session['id'],)))
            managed_kinds = {row['kind'] for row in rows if not row['external_source']}
            rows = [row for row in rows if not row['external_source'] or row['kind'] not in managed_kinds]
            md_row = next((row for row in reversed(rows) if row['kind'] == 'transcript_md'), None)
            if md_row is None:
                continue
            md = Path(md_row['path'])
            if not md.is_relative_to(root):
                continue
            if not md.is_file():
                missing.append(session['id'])
                continue
            slug = re.sub('[^a-z0-9]+', '-', (session['meeting_title'] or session['call_title'] or session['source_app'] or 'call').lower()).strip('-')[:48] or 'call'
            stamp = datetime.fromtimestamp(session['started_at_ms']/1000).strftime('%Y-%m-%d_%H-%M-%S')
            folder = md.parent if not md_row['external_source'] and md.name == 'transcript.md' and (md.parent/'Data').is_dir() else root/f'{stamp}_{slug}_s{session["id"]}'
            if md_row['external_source'] and folder == md.parent:
                folder = folder.with_name(folder.name + '-organized')
            calls[session['id']] = folder
            for row in rows:
                source = Path(row['path'])
                if not source.is_relative_to(root) or not source.resolve().is_relative_to(root) or not source.is_file():
                    continue
                relative = {'transcript_md':'transcript.md','transcript_jsonl':'Data/transcript.jsonl','audio_m4a':'Audio/recording.m4a','audio_mic_flac':f'Audio/{source.name}','audio_sys_flac':f'Audio/{source.name}'}.get(row['kind'])
                if relative is None:
                    history = 'Recap-history' if row['kind'].startswith('recap_') else 'Data/Transcription-history'
                    relative = f'{history}/job-{row["recap_job_id"] or row["id"]}/{source.name}'
                target = folder/relative
                if row['kind'] == 'transcript_md':
                    transcripts[session['id']] = (source, target)
                if source != target:
                    plan.append(ArchiveCopy('artifact', row['id'], session['id'], source, target, not row['external_source']))
            destinations = set()
            for image in db.connection.execute('SELECT * FROM call_images WHERE session_id=? ORDER BY id', (session['id'],)):
                source = Path(image['path'])
                if not source.is_file():
                    raise DatabaseError('A registered call image is missing. Restore it before organizing.')
                target = folder/'Screenshots'/source.name
                if target in destinations or (source != target and target.exists()):
                    target = folder/'Screenshots'/f"{image['id']}-{source.name}"
                while target in destinations or (source != target and target.exists()):
                    target = target.with_name('_' + target.name)
                destinations.add(target)
                if source != target:
                    owned = not image['external_source'] and source.resolve().is_relative_to(root)
                    plan.append(ArchiveCopy('image', image['id'], session['id'], source, target, owned))
                image_links.setdefault(session['id'], {})[source.resolve()] = target.relative_to(folder)
            aux = db.connection.execute("SELECT * FROM call_aux_files WHERE session_id=? AND kind='edit_history'", (session['id'],)).fetchone()
            if aux:
                source = Path(aux['path'])
                info = source.lstat() if source.exists() else None
                if info and (info.st_dev, info.st_ino) == (aux['device'], aux['inode']):
                    target = folder/'transcript-edits.jsonl'
                    if source != target:
                        plan.append(ArchiveCopy('history', 0, session['id'], source, target, source.resolve().is_relative_to(root)))
        report = {'sessions':len(calls), 'files':len(plan), 'missing_transcript_sessions':missing, 'applied':False}
        if not apply or not plan:
            return report
        stamp = datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%S%fZ')
        backup = root.with_name(root.name+'.backup-'+stamp)
        backup.mkdir(mode=0o700)
        shutil.copytree(root, backup/'Files', symlinks=True)
        with closing(sqlite3.connect(backup/'ascolto.sqlite3')) as snapshot:
            db.connection.backup(snapshot)
        os.chmod(backup/'ascolto.sqlite3', 0o600)
        report['backup'] = str(backup)
        created, rewritten, image_directories = [], {}, {}
        try:
            for folder in calls.values():
                if folder.resolve() != folder:
                    raise DatabaseError('An archive destination contains a symbolic link')
                folder.mkdir(mode=0o700,parents=True,exist_ok=True)
            for copy in plan:
                source, target = copy.source, copy.target
                if target.parent.resolve() != target.parent:
                    raise DatabaseError('An archive destination contains a symbolic link')
                if copy.kind == 'image' and not target.parent.exists():
                    target.parent.mkdir(mode=0o700, parents=True)
                    image_directories[copy.session] = target.parent
                else:
                    target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
                if target.exists() or target.is_symlink():
                    raise DatabaseError('An archive destination is already occupied')
                created.append(target)
                shutil.copy2(source, target)
                os.chmod(target, 0o600)
                if digest(target) != digest(source):
                    raise DatabaseError('Archive copy verification failed; originals were kept')
            replacements = {str(item.source):str(item.target) for item in plan if item.kind == 'artifact'}
            def relocate(value):
                if isinstance(value, str): return replacements.get(value, value)
                if isinstance(value, dict): return {key:relocate(item) for key,item in value.items()}
                if isinstance(value, list): return [relocate(item) for item in value]
                return value
            with db.publishing_aux_files() as new_history, db.transaction():
                for copy in plan:
                    if copy.kind == 'artifact':
                        if copy.owned:
                            db.connection.execute('UPDATE artifacts SET path=? WHERE id=?', (str(copy.target), copy.identifier))
                        else:
                            db.connection.execute('INSERT INTO artifacts(session_id,recap_job_id,kind,path,state,created_at_ms,sha256) SELECT session_id,recap_job_id,kind,?,state,created_at_ms,sha256 FROM artifacts WHERE id=?', (str(copy.target), copy.identifier))
                    elif copy.kind == 'image':
                        db.connection.execute('UPDATE call_images SET path=?,external_source=0 WHERE id=?', (str(copy.target),copy.identifier))
                    else:
                        info = copy.target.lstat()
                        db.connection.execute("UPDATE call_aux_files SET path=?,device=?,inode=? WHERE session_id=? AND kind='edit_history'",
                                              (str(copy.target),info.st_dev,info.st_ino,copy.session))
                for session, folder in image_directories.items():
                    info = folder.lstat()
                    db.connection.execute("INSERT INTO call_aux_files VALUES(?,'image_directory',?,?,?) ON CONFLICT(session_id,kind) DO UPDATE SET path=excluded.path,device=excluded.device,inode=excluded.inode",
                                          (session,str(folder),info.st_dev,info.st_ino))
                for session, folder in calls.items():
                    metadata = db.connection.execute('SELECT metadata_json FROM sessions WHERE id=?',(session,)).fetchone()[0]
                    db.connection.execute('UPDATE sessions SET metadata_json=? WHERE id=?',(json.dumps(relocate(json.loads(metadata))),session))
                for copy in plan:
                    if copy.kind != 'artifact':
                        continue
                    target = copy.target
                    if target.suffix == '.jsonl':
                        rows = [json.loads(line) for line in target.read_text(encoding='utf-8').splitlines() if line.strip()]
                        changed = [relocate(row) for row in rows]
                        if target.name == 'transcript.jsonl' and not any(row.get('event') == 'edit' for row in changed):
                            # Older transcripts kept corrections only in the sidecar.
                            edits = [json.loads(line) for line in db.edit_history(copy.session)]
                            end = next((i for i, row in enumerate(changed) if row.get('event') == 'session_end'), len(changed))
                            changed[end:end] = edits
                        if changed != rows:
                            atomic_text(target, ''.join(json.dumps(row,ensure_ascii=False)+'\n' for row in changed))
                            db.connection.execute('UPDATE artifacts SET sha256=? WHERE path=?',(digest(target),str(target)))
                for session, links in image_links.items():
                    source, target = transcripts[session]
                    def update_link(match):
                        link = links.get((source.parent / match['link']).resolve())
                        if link is None:
                            return match[0]
                        start, end = match.span('link')
                        return match[0][:start-match.start()] + str(link) + match[0][end-match.start():]
                    original = target.read_text(encoding='utf-8')
                    updated = _IMAGE_LINE.sub(update_link, original)
                    if original != updated:
                        if target not in created:
                            rewritten[target] = original
                        atomic_text(target, updated)
                        db.connection.execute('UPDATE artifacts SET sha256=? WHERE path=?', (digest(target), str(target)))
                for session, folder in calls.items():
                    if not any(item.kind == 'history' and item.session == session for item in plan):
                        db.publish_edit_history(session, folder/'transcript.md', db.edit_history(session), new_history)
        except BaseException:
            for target, content in rewritten.items():
                atomic_text(target, content)
            for target in created:
                target.unlink(missing_ok=True)
            raise
        # The DB now points to verified copies. Retained backups make cleanup recoverable.
        retained = {item.source for item in plan if not item.owned} | {item.target for item in plan}
        for source in {item.source for item in plan if item.owned} - retained:
            if not db.connection.execute('SELECT 1 FROM call_images WHERE path=? UNION ALL SELECT 1 FROM artifacts WHERE path=?', (str(source),str(source))).fetchone():
                source.unlink(missing_ok=True)
        for session, folder in calls.items():
            rows = db.connection.execute("SELECT a.path,a.kind FROM artifacts a JOIN recap_jobs j ON j.id=a.recap_job_id WHERE a.session_id=? AND j.phase='final' AND j.status='completed' AND a.kind IN ('recap_md','recap_json') ORDER BY j.id DESC", (session,))
            published = set()
            for row in rows:
                if row['kind'] in published: continue
                target = folder/('recap.md' if row['kind']=='recap_md' else 'Data/recap.json')
                atomic_text(target,Path(row['path']).read_text(encoding='utf-8'))
                published.add(row['kind'])
        old_directories = {directory for item in plan if item.owned for directory in item.source.parents
                           if directory != root and directory.is_relative_to(root)}
        for directory in sorted(old_directories, key=lambda p:len(p.parts), reverse=True):
            if directory.is_dir() and not directory.is_symlink():
                try: directory.rmdir()
                except OSError: pass
        report['applied'] = True
        return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--config', required=True)
    parser.add_argument('--apply', action='store_true', help='Back up, verify copies and update artifact references; default is a dry run')
    args = parser.parse_args()
    print(json.dumps(organize(args.config,args.apply),indent=2))


if __name__ == '__main__':
    main()
