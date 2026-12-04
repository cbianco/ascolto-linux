#!/usr/bin/env python3
"""Background bootstrap, recovery and persisted AI task orchestration."""
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import sys

from ascolto_database import Database, DatabaseError, import_folder, now_ms, session_candidates
from ascolto_files import atomic_text
from ascolto_job_diagnostics import JobDiagnostics, DiagnosticStorageError


def session_directory(db, session):
    source = db.connection.execute("SELECT path FROM artifacts WHERE session_id=? AND kind='transcript_md' AND state='ready' ORDER BY id LIMIT 1", (session,)).fetchone()
    if not source:
        raise DatabaseError('The session has no saved transcript')
    path = Path(source[0])
    return path.parent if path.name == 'transcript.md' else path.with_suffix('')


def archive_status(db):
    result = {'directory': db.settings()['output_dir']}
    row = db.connection.execute("SELECT a.session_id,a.path FROM artifacts a JOIN sessions s ON s.id=a.session_id WHERE a.kind='transcript_md' AND a.state='ready' AND CASE WHEN json_valid(s.metadata_json) THEN json_extract(s.metadata_json,'$.native_transcription_source_session') END IS NULL ORDER BY s.started_at_ms DESC,s.id DESC,a.id DESC LIMIT 1").fetchone()
    if row:
        result.update(transcript=row['path'], call_directory=str(session_directory(db, row['session_id'])))
    # A newer empty call must not hide the most recent readable final recap.
    for recap in db.connection.execute("SELECT a.path FROM artifacts a JOIN recap_jobs j ON a.recap_job_id=j.id JOIN sessions s ON s.id=a.session_id WHERE a.kind='recap_md' AND a.state='ready' AND j.status='completed' AND j.phase='final' AND CASE WHEN json_valid(s.metadata_json) THEN json_extract(s.metadata_json,'$.native_transcription_source_session') END IS NULL ORDER BY s.started_at_ms DESC,j.id DESC,a.id DESC"):
        if Path(recap[0]).is_file():
            result['recap'] = recap[0]
            break
    return result


def bootstrap(config, platform):
    config = Path(config).expanduser().absolute()
    config.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    with Database(config.with_name('ascolto.sqlite3')) as db:
        if not db.connection.execute('SELECT 1 FROM bootstrap_state WHERE config_path=?', (str(config),)).fetchone():
            with db.transaction():
                if config.is_file():
                    db.import_config(config, platform)
                ai = config.with_name('ai-providers.json')
                if ai.is_file() and not db.connection.execute('SELECT 1 FROM legacy_imports WHERE source_path=?', (str(ai.resolve()),)).fetchone():
                    db.import_ai_settings(ai)
                keyword_path = Path(db.settings()['keywords_path'] or config.with_name('keywords.txt'))
                if keyword_path.is_file() and not db.connection.execute('SELECT 1 FROM legacy_imports WHERE source_path=?', (str(keyword_path.resolve()),)).fetchone():
                    db.import_keywords(keyword_path)
                output = db.settings()['output_dir']
                # Only real native session names in the configured archive root are candidates.
                # No repository, fixture, benchmark, recursive or global search is performed.
                if output:
                    known = {r[0] for r in db.connection.execute('SELECT path FROM artifacts')}
                    for source in session_candidates(output, 'macos' if platform == 'macos' else 'linux'):
                        if str(source.resolve()) not in known:
                            db.import_session(source)
                db.connection.execute('INSERT INTO bootstrap_state VALUES(?,?)', (str(config), now_ms()))
        recover_exports(db)
        reconcile_jobs(db, config)


def reconcile_jobs(db, config):
    """Fail orphaned attempts without retrying a provider call or interrupting a live worker."""
    jobs = list(db.connection.execute("SELECT id,session_id,task FROM recap_jobs WHERE status IN ('queued','validating','running')"))
    for job in jobs:
        path = Path(config).with_name(f".session-{job['session_id']}-{job['task']}.lock")
        descriptor = os.open(path, os.O_CREAT | os.O_RDWR, 0o600)
        with os.fdopen(descriptor, 'a') as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                continue
            current = db.connection.execute('SELECT status FROM recap_jobs WHERE id=?', (job['id'],)).fetchone()
            if current and current[0] in ('queued','validating','running'):
                from ascolto_diagnostics import cancellation_requested, clear_cancellation
                cancelled = cancellation_requested(config, job['id'])
                db.update_job(job['id'], 'cancelled' if cancelled else 'failed', error_code='cancelled' if cancelled else 'interrupted')
                clear_cancellation(config, job['id'])


def recover_exports(db, session_id=None):
    pending = list(db.connection.execute("""
        SELECT s.id,s.legacy_source,
               (SELECT path FROM artifacts WHERE session_id=s.id AND kind='transcript_md' ORDER BY id DESC LIMIT 1) md,
               (SELECT path FROM artifacts WHERE session_id=s.id AND kind='transcript_jsonl' ORDER BY id DESC LIMIT 1) jsonl
        FROM export_outbox o JOIN sessions s ON s.id=o.session_id
        WHERE (? IS NULL OR s.id=?)""", (session_id, session_id)))
    for row in pending:
        if row['legacy_source'] or (row['md'] and row['jsonl']):
            db.publish_exports(row['id'], row['md'], row['jsonl'])


def _session(db, transcript=None, session_id=None):
    if session_id is not None:
        if type(session_id) is not int or session_id <= 0:
            raise DatabaseError('Choose a valid persisted session')
        row = db.connection.execute('SELECT id FROM sessions WHERE id=?', (session_id,)).fetchone()
    elif transcript:
        row = db.connection.execute('SELECT session_id FROM artifacts WHERE path=?', (str(Path(transcript).resolve()),)).fetchone()
    else:
        row = db.connection.execute("SELECT id FROM sessions WHERE state IN ('recording','paused','completed') AND CASE WHEN json_valid(metadata_json) THEN json_extract(metadata_json,'$.native_transcription_source_session') END IS NULL ORDER BY started_at_ms DESC,id DESC LIMIT 1").fetchone()
    if not row:
        raise DatabaseError('No persisted session is available for this task')
    return row[0]


def _transcript_source(db, session):
    return db.connection.execute(
        """SELECT a.path, coalesce((SELECT max(id) FROM utterance_edits WHERE session_id=?1 AND author='user'),0) AS revision
           FROM artifacts a WHERE a.session_id=?1 AND a.kind='transcript_jsonl' AND a.state='ready'
           AND NOT EXISTS (SELECT 1 FROM export_outbox WHERE session_id=?1)
           ORDER BY a.id DESC LIMIT 1""", (session,)).fetchone()


def handle_request(manager, request):
    from ai_workflows import refresh_transcription_models, TaskSelection, WorkflowRunner, load_turns, decoded_channels, channel_durations, WorkflowError, MAX_SOURCE_BYTES
    operation = request['action']
    if operation == 'refresh_transcription_models':
        models = refresh_transcription_models(manager)
        return {'message': f'Loaded {len(models)} dedicated OpenRouter transcription models.'}
    with manager.database() as db:
        if operation == 'diagnostics':
            from ascolto_diagnostics import snapshot
            reconcile_jobs(db, manager.path)
            db.connection.execute('BEGIN')
            try:
                return snapshot(db, manager.path)
            finally:
                db.connection.rollback()
        if operation == 'cancel_job':
            from ascolto_diagnostics import cancel_job
            return cancel_job(db, manager.path, request.get('job_id'))
        if operation == 'archive_path':
            kind = request.get('kind')
            if kind not in ('call_directory', 'transcript', 'recap'):
                raise DatabaseError('Choose a supported archive item')
            path = archive_status(db).get(kind)
            if not path or not Path(path).exists():
                raise WorkflowError('not_available', 'No saved file is available for this session yet.')
            return {'open_path': path, 'is_directory': kind == 'call_directory'}
        if operation == 'section':
            db.update_settings({'settings_section': request['section']})
            return {}
        if operation == 'keywords':
            with db.transaction():
                db.connection.execute('DELETE FROM keywords')
                db._insert_keywords(request.get('text', ''))
            return {'message': 'Custom keywords saved.'}
        if operation == 'transcription_preferences':
            provider, model = request.get('provider', 'openrouter'), request.get('model', '')
            enabled, consent = bool(request.get('enabled')), bool(request.get('cloud_audio_opt_in'))
            if model:
                WorkflowRunner(manager)._catalog(TaskSelection(provider, model), 'transcription')
                connection = db.connection.execute('SELECT id FROM ai_connections WHERE credential_ref=? AND disconnected_at_ms IS NULL', (provider,)).fetchone()
                if not connection:
                    raise WorkflowError('not_connected', 'Connect OpenRouter and refresh its transcription catalog first.')
                identifier = connection[0]
            else:
                identifier, model, enabled = None, None, False
            if enabled and not consent:
                raise WorkflowError('audio_consent_required', 'Allow uploading saved channel audio before enabling cloud transcription.')
            language = request.get('language', 'auto')
            with db.transaction():
                db.connection.execute('UPDATE transcription_preferences SET connection_id=?,model_id=?,language=?,enabled=?,cloud_audio_opt_in=? WHERE id=1', (identifier, model, language, int(enabled), int(consent)))
            return {'message': 'Post-call transcription preferences saved. The on-device model selection is unchanged.'}
        session = _session(db, request.get('transcript'), request.get('session_id'))
        source_session = request.get('source_session_id', session)
        if type(source_session) is not int or not 0 < source_session < 2**63:
            raise WorkflowError('invalid_source', 'Choose a valid transcript version.')
        if source_session != session:
            version = db.connection.execute(
                """SELECT 1 FROM sessions s WHERE s.id=? AND s.state='completed'
                   AND CASE WHEN json_valid(s.metadata_json) THEN json_extract(s.metadata_json,'$.native_transcription_source_session') END=?
                   AND NOT EXISTS (SELECT 1 FROM native_transcription_jobs j WHERE j.session_id=s.id AND j.state!='completed')""",
                (source_session, session)).fetchone()
            if operation != 'recap' or not version:
                raise WorkflowError('invalid_source', 'Select a completed transcript version belonging to this call.')
        recover_exports(db, source_session)
        source = _transcript_source(db, source_session)
        if not source:
            raise WorkflowError('invalid_source', 'The committed local transcript has not been exported. Retry after saving finishes.')
        transcription = operation in ('transcription', 'plan_transcription')
        task = 'transcription' if transcription else 'recap'
        input_budget = request.get('input_budget', 12000)
        if type(input_budget) is not int or not 4096 <= input_budget <= MAX_SOURCE_BYTES:
            raise WorkflowError('invalid_request', 'Choose a bounded recap input budget between 4096 and 16777216 bytes.')
        state = db.connection.execute('SELECT state FROM sessions WHERE id=?', (session,)).fetchone()[0]
        if request.get('automatic') and state != 'completed':
            raise WorkflowError('invalid_source', 'Automatic AI tasks require a successfully saved session.')
        if operation != 'provisional_recap' and state not in ('completed', 'failed'):
            raise WorkflowError('invalid_source', 'Wait for the session to finish saving, or request a provisional recap so far.')
        preference = db.connection.execute('SELECT * FROM ' + ('transcription_preferences' if transcription else 'recap_preferences') + ' WHERE id=1').fetchone()
        if request.get('automatic') and not preference['enabled' if transcription else 'auto_generate']:
            return {'message': 'Automatic task is disabled.'}
        selection = db.task_selection(task)
        for field in ('provider', 'model'):
            if 'expected_' + field in request and request['expected_' + field] != selection[field]:
                raise WorkflowError('selection_changed', 'The selected provider or model changed. Refresh activity before requesting a new attempt.')
        chosen = TaskSelection(selection['provider'], selection['model'])
        turns = load_turns(source[0], allow_empty=transcription)
        archive = None
        plan = None
        if transcription:
            if operation != 'plan_transcription' and not selection['cloud_audio_opt_in']:
                raise WorkflowError('audio_consent_required', 'Allow saved channel audio uploads in Transcription settings first.')
            audio = {r['kind']: r['path'] for r in db.connection.execute("SELECT kind,path FROM artifacts WHERE session_id=? AND state='ready' AND kind LIKE 'audio_%'", (session,))}
            archive = audio.get('audio_m4a') or ({'MIC': audio['audio_mic_flac'], 'SYS': audio['audio_sys_flac']} if 'audio_mic_flac' in audio and 'audio_sys_flac' in audio else None)
            if not archive:
                raise WorkflowError('invalid_source', 'Save audio for this session before requesting full post-call transcription.')
            runner = WorkflowRunner(manager, max_requests=4096, session_id=str(session))
            runner._catalog(chosen, task)
            with decoded_channels(archive, {'MIC', 'SYS'}, 'ffmpeg') as channels:
                spans = runner.plan_transcription(chosen, turns, scope='full', durations=channel_durations(channels), enforce_limit=False)
            plan = {'requests': len(spans), 'upload_seconds': sum(end-start for _, start, end in spans), 'provider': chosen.provider, 'model': chosen.model, 'max_requests': 4096}
            if len(spans) > 4096:
                raise WorkflowError('request_limit', 'This complete audio plan exceeds 4096 requests. No audio was uploaded.')
            if operation == 'plan_transcription':
                return {**plan, 'message': f"Full audio plan: {len(spans)} requests, {plan['upload_seconds']:.0f} channel-seconds to {chosen.provider} / {chosen.model}. No audio uploaded."}
            if not selection['cloud_audio_opt_in']:
                raise WorkflowError('audio_consent_required', 'Allow saved channel audio uploads in Transcription settings first.')
        lock_path = manager.path.with_name(f'.session-{session}-{task}.lock')
        with open(lock_path, 'a') as lock:
            os.chmod(lock_path, 0o600)
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise WorkflowError('task_busy', 'This session already has an active request for this task.') from None
            if _transcript_source(db, source_session) != source:
                raise WorkflowError('invalid_source', 'This call changed while the request was being prepared.')
            if request.get('automatic') and db.connection.execute("SELECT 1 FROM recap_jobs WHERE session_id=? AND task=? AND phase='final'", (session, task)).fetchone():
                return {'message': 'The automatic task is already queued or completed.'}
            from dataclasses import asdict
            source_digest = hashlib.sha256(json.dumps([asdict(turn) for turn in turns], sort_keys=True, ensure_ascii=False, separators=(',', ':')).encode())
            if archive:
                for path in sorted(archive.values()) if isinstance(archive, dict) else [archive]:
                    with open(path, 'rb') as audio_input:
                        for block in iter(lambda: audio_input.read(1024*1024), b''):
                            source_digest.update(block)
            digest = source_digest.hexdigest()
            previous_job = db.connection.execute("SELECT status FROM recap_jobs WHERE session_id=? AND task=? AND phase=? ORDER BY id DESC LIMIT 1",
                                                (session, task, 'provisional' if operation == 'provisional_recap' else 'final')).fetchone()
            resume = bool(previous_job and previous_job['status'] in ('failed', 'cancelled'))
            with db.transaction():
                job = db.enqueue_job(task, session, preference['connection_id'], chosen.model, selection['language'], digest)
                if not transcription:
                    db.connection.execute('INSERT INTO recap_sources(job_id,source_session_id,edit_revision) VALUES(?,?,?)',
                                          (job, source_session, source['revision']))
                if operation == 'provisional_recap':
                    db.connection.execute("UPDATE recap_jobs SET phase='provisional' WHERE id=?", (job,))
            from ascolto_diagnostics import CancellableManager, clear_cancellation
            cancellable = CancellableManager(manager, manager.path, job)
            call_directory = session_directory(db, session)
            output_root = call_directory / ('Data/Transcription-history' if transcription else 'Recap-history')
            output = output_root / f'job-{job}'
            diagnostics = JobDiagnostics(manager.path, job)
            def event_sink(event):
                cancellable.check()
                diagnostics.record({**event, 'stage': 'registering_artifacts', 'status': 'running'}
                                   if event['status'] == 'completed' else event)
                if event['status'] not in ('completed', 'failed'):
                    current = db.connection.execute('SELECT status FROM recap_jobs WHERE id=?', (job,)).fetchone()
                    # Repeated chunk-level running events must not reset the
                    # initial request timestamp used by activity elapsed time.
                    if current[0] != event['status']:
                        db.update_job(job, event['status'])
            runner = WorkflowRunner(cancellable, event_sink=event_sink, max_requests=max(64, plan['requests']) if plan else 4096, session_id=str(session), input_budget=input_budget,
                                    checkpoint_dir=None if transcription else output_root / '.validated-chunks', reuse_checkpoints=resume)
            try:
                for directory in (output_root, output):
                    directory.mkdir(parents=True, exist_ok=True, mode=0o700)
                    os.chmod(directory, 0o700)
                if transcription:
                    runner.transcribe(chosen, archive, turns, output, cloud_audio_opt_in=True, scope='full', language=None if selection['language'] == 'auto' else selection['language'])
                    artifacts = [('transcript.cloud.ai.jsonl', 'cloud_jsonl'), ('transcript.cloud.ai.md', 'cloud_md')]
                else:
                    mode = 'provisional' if operation == 'provisional_recap' else 'final'
                    # Go requires saved explicit acknowledgment, never client impersonation.
                    acknowledged = db.connection.execute("SELECT value FROM native_settings WHERE key='go_policy_acknowledged'").fetchone()
                    runner.recap(chosen, turns, output, language=selection['language'], mode=mode, allow_go=bool(acknowledged and acknowledged[0] == '1'))
                    prefix = 'recap.provisional.ai' if mode == 'provisional' else 'recap.ai'
                    artifacts = [(prefix+'.json', 'recap_json'), (prefix+'.md', 'recap_md')]
                with db.transaction():
                    cancellable.check()
                    for filename, kind in artifacts:
                        target = output / filename
                        db.register_artifact(session, kind, target, job_id=job, sha256=hashlib.sha256(target.read_bytes()).hexdigest())
                    if not transcription and mode == 'final':
                        for filename, target in ((prefix+'.json', call_directory/'Data'/'recap.json'), (prefix+'.md', call_directory/'recap.md')):
                            atomic_text(target, (output/filename).read_text(encoding='utf-8'))
                    db.update_job(job, 'completed')
                previous = diagnostics.records[-1] if diagnostics.records else {}
                try:
                    diagnostics.record({**previous, 'stage': 'completed', 'status': 'completed'})
                except DiagnosticStorageError:
                    pass  # Completed artifacts and database state are already durable.
                for checkpoint in runner.checkpoint_paths:
                    try:
                        checkpoint.unlink(missing_ok=True)
                    except OSError:
                        pass  # Cache cleanup cannot turn a durable recap into a failure.
                return {'job_id': job, 'output_dir': str(output), 'session_dir': str(call_directory), 'message': f'{task.capitalize()} completed. Artifacts: {call_directory}', 'plan': plan}
            except BaseException as error:
                code = getattr(error, 'code', 'storage_error' if isinstance(error, OSError) else 'workflow_error')
                error.details = {**getattr(error, 'details', {}), 'job_id': job}
                db.update_job(job, 'cancelled' if code == 'cancelled' else 'failed', error_code=code if isinstance(code, str) and code.replace('_', '').isalnum() and len(code) <= 64 else 'workflow_error')
                try:
                    previous = diagnostics.records[-1] if diagnostics.records else {}
                    diagnostics.record({**previous, **getattr(error, 'details', {}),
                                        'status': 'cancelled' if code == 'cancelled' else 'failed'})
                except DiagnosticStorageError:
                    pass  # Keep the original failure and its durable database state.
                raise
            finally:
                clear_cancellation(manager.path, job)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--config', required=True)
    parser.add_argument('--platform', choices=['macos', 'linux'])
    parser.add_argument('--transcript')
    parser.add_argument('--folder')
    parser.add_argument('--session-id', type=int)
    parser.add_argument('--input-budget', type=int, default=12000, help='Per-attempt recap source byte budget, also bounded by the model context')
    parser.add_argument('action', choices=['bootstrap', 'publish', 'automatic', 'automatic_audio', 'recap', 'transcription', 'plan_transcription', 'import-folder', 'prepare-import-edit'])
    args = parser.parse_args(argv)
    try:
        if args.action == 'bootstrap':
            bootstrap(args.config, args.platform)
            result = {'message': 'Storage bootstrap and export recovery completed.'}
        elif args.action == 'import-folder':
            if not args.folder:
                raise DatabaseError('Choose a folder to import')
            config = Path(args.config).expanduser().absolute()
            config.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
            with Database(config.with_name('ascolto.sqlite3')) as db:
                result = import_folder(db, args.folder, args.platform)
        elif args.action in ('publish', 'prepare-import-edit'):
            if not args.session_id or args.session_id < 1:
                raise DatabaseError('Choose a valid persisted session')
            with Database(Path(args.config).with_name('ascolto.sqlite3')) as db:
                if args.action == 'prepare-import-edit':
                    db.reserve_import_targets(args.session_id)
                    result = {'message': 'Writable transcript paths reserved.'}
                else:
                    recover_exports(db, args.session_id)
                    result = {'message': 'Transcript exports published.'}
        else:
            from ai_providers import ProviderManager
            manager = ProviderManager(args.config)
            action = 'transcription' if args.action == 'automatic_audio' else 'recap' if args.action == 'automatic' else args.action
            result = handle_request(manager, {'action': action, 'transcript': args.transcript, 'automatic': args.action.startswith('automatic'), 'input_budget': args.input_budget})
        print(json.dumps({'ok': True, 'result': result}))
        return 0
    except Exception as error:
        from ascolto_job_diagnostics import safe_details
        print(json.dumps({'ok': False, 'error_code': getattr(error, 'code', 'storage_error'),
                          'details': safe_details(getattr(error, 'details', {})),
                          'message': str(error) if isinstance(error, DatabaseError) or hasattr(error, 'code') else 'Storage or workflow failed. Existing local artifacts have been retained.'}))
        if args.action == 'bootstrap':
            print('Storage bootstrap failed: ' + str(error), file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
