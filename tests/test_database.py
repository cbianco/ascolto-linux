#!/usr/bin/env python3
"""Storage regressions without audio hardware, network, or actual credentials."""
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))
import ascolto_database as storage
import ascolto_runtime


class DatabaseTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="ascolto-db-é'")
        self.root = Path(self.temporary.name)
        self.path = self.root / "l'appel.sqlite3"
        self.db = storage.Database(self.path)

    def tearDown(self):
        self.db.close()
        self.temporary.cleanup()

    def scalar(self, sql, parameters=()):
        return self.db.connection.execute(sql, parameters).fetchone()[0]

    def session(self):
        return self.db.connection.execute("INSERT INTO sessions(started_at_ms,state,capture_backend) VALUES(1000,'recording','test')").lastrowid

    def ai(self):
        return {'version': 1, 'automatic_recaps': True, 'selected_provider': 'openrouter', 'language': 'Italian', 'host_id': 'urn:uuid:original', 'profiles': {'openrouter': {'models': [{'id': 'actual/model', 'name': 'Actual model', 'api': {'family': 'openai', 'base_url': 'https://example.invalid/v1'}}], 'model': 'actual/model', 'verified_at': 100}}, 'accounts': [], 'chatgpt_welcomed': True}

    def test_connection_pragmas_and_permissions(self):
        self.assertEqual(self.scalar('PRAGMA foreign_keys'), 1)
        self.assertEqual(self.scalar('PRAGMA busy_timeout'), 1500)
        self.assertEqual(self.scalar('PRAGMA journal_mode'), 'wal')
        self.assertEqual(self.path.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.scalar('SELECT count(*) FROM schema_migrations'), 1)
        self.assertEqual(self.scalar('SELECT enabled FROM transcription_preferences'), 0)
        self.assertEqual(self.scalar('SELECT cloud_audio_opt_in FROM transcription_preferences'), 0)

    def test_version_one_migration_preserves_rows_and_private_backup(self):
        path = self.root / "version-one.sqlite3"
        schema = Path(storage.__file__).with_name('database_schema.sql').read_text()
        with sqlite3.connect(path) as source:
            source.executescript(schema.split('-- Native deferred transcription schema version 2.')[0])
            source.execute('INSERT INTO schema_migrations VALUES(1,0)')
            source.execute(f'PRAGMA application_id={storage.APPLICATION_ID}')
            source.execute('PRAGMA user_version=1')
            source.execute("INSERT INTO sessions(id,started_at_ms,state,capture_backend) VALUES(17,1000,'completed','test')")
            source.execute("INSERT INTO utterances(session_id,channel,start_ms,end_ms,text) VALUES(17,'MIC',0,10,'Keep original')")
        with storage.Database(path) as migrated:
            self.assertEqual(migrated.connection.execute('PRAGMA user_version').fetchone()[0], 4)
            self.assertEqual(migrated.connection.execute('SELECT text FROM utterances').fetchone()[0], 'Keep original')
            self.assertEqual(migrated.connection.execute('SELECT version FROM schema_migrations ORDER BY version').fetchall()[0][0], 1)
            self.assertEqual(migrated.connection.execute('SELECT count(*) FROM native_transcription_jobs').fetchone()[0], 0)
        backups = [p for p in self.root.glob(path.name + '.schema-v1-backup-*') if not p.name.endswith(('-wal', '-shm'))]
        self.assertEqual(len(backups), 1)
        self.assertEqual(backups[0].stat().st_mode & 0o777, 0o600)
        with sqlite3.connect(f'file:{backups[0]}?mode=ro', uri=True) as backup:
            self.assertEqual(backup.execute('PRAGMA user_version').fetchone()[0], 1)
            self.assertEqual(backup.execute('SELECT text FROM utterances').fetchone()[0], 'Keep original')
        with storage.Database(path):
            pass
        self.assertEqual(len([p for p in self.root.glob(path.name + '.schema-v1-backup-*') if not p.name.endswith(('-wal', '-shm'))]), 1)

    def test_v3_migration_preserves_imported_assets_and_unverified_trash_plans(self):
        path = self.root / 'v3.sqlite3'
        schema = Path(storage.__file__).with_name('database_schema.sql').read_text()
        source = '/external/Edited transcripts/call-old/Data/transcript.jsonl'
        md = '/external/Edited transcripts/call-old/transcript.md'
        private = '/settings/Edited transcripts/call-5-private/transcript.md'
        plan = json.dumps({'/external/user-file.png': {'volume': 'fixture', 'files': {}}})
        with sqlite3.connect(path) as old:
            old.executescript(schema.split('-- Archive ownership and recap source schema version 4.')[0])
            old.execute('INSERT INTO schema_migrations VALUES(3,0)')
            old.execute(f'PRAGMA application_id={storage.APPLICATION_ID}')
            old.execute('PRAGMA user_version=3')
            old.execute("INSERT INTO sessions(id,started_at_ms,state,capture_backend,legacy_source) VALUES(5,1,'completed','test',?)", (source,))
            for file, kind in ((md, 'transcript_md'), (source, 'transcript_jsonl'), (private, 'transcript_md')):
                old.execute("INSERT INTO artifacts(session_id,kind,path,state,created_at_ms) VALUES(5,?,?,'ready',1)", (kind, file))
            old.execute("INSERT INTO call_images(session_id,path,offset_ms,source,created_at_ms) VALUES(5,'/external/photo.png',123,'dropped',1)")
            old.execute("INSERT INTO native_settings VALUES('macos.trash.abc',?)", (plan,))
        with storage.Database(path) as db:
            self.assertEqual(dict(db.connection.execute('SELECT path,external_source FROM artifacts')), {source: 1, md: 1, private: 0})
            self.assertEqual(tuple(db.connection.execute('SELECT offset_ms,external_source FROM call_images').fetchone()), (123, 1))
            self.assertEqual(dict(db.connection.execute("SELECT key,value FROM native_settings")), {'macos.unverified-trash-v3.abc': plan})
            self.assertFalse(list(db.connection.execute('PRAGMA foreign_key_check')))

    def test_version_two_migration_adds_images_and_corrections(self):
        path = self.root / "version-two.sqlite3"
        schema = Path(storage.__file__).with_name('database_schema.sql').read_text()
        with sqlite3.connect(path) as source:
            source.executescript(schema.split('-- Call images and transcript corrections schema version 3.')[0])
            source.execute('INSERT INTO schema_migrations VALUES(2,0)')
            source.execute(f'PRAGMA application_id={storage.APPLICATION_ID}')
            source.execute('PRAGMA user_version=2')
            source.execute("INSERT INTO sessions(id,started_at_ms,state,capture_backend) VALUES(5,1000,'completed','test')")
        with storage.Database(path) as migrated:
            connection = migrated.connection
            self.assertEqual(connection.execute('PRAGMA user_version').fetchone()[0], 4)
            self.assertEqual([row[0] for row in connection.execute('SELECT version FROM schema_migrations ORDER BY version')], [2, 3, 4])
            self.assertEqual(connection.execute('SELECT count(*) FROM call_images').fetchone()[0], 0)
            self.assertEqual(connection.execute('SELECT count(*) FROM utterance_edits').fetchone()[0], 0)
        self.assertEqual(len([p for p in self.root.glob(path.name + '.schema-v2-backup-*') if not p.name.endswith(('-wal', '-shm'))]), 1)

    def test_failed_version_one_migration_rolls_back_schema(self):
        path = self.root / "migration-failure.sqlite3"
        schema_path = Path(storage.__file__).with_name('database_schema.sql')
        schema = schema_path.read_text()
        with sqlite3.connect(path) as source:
            source.executescript(schema.split('-- Native deferred transcription schema version 2.')[0])
            source.execute('INSERT INTO schema_migrations VALUES(1,0)')
            source.execute(f'PRAGMA application_id={storage.APPLICATION_ID}')
            source.execute('PRAGMA user_version=1')
        with patch.object(Path, 'read_text', return_value=schema + '\nINVALID MIGRATION;\n'):
            with self.assertRaises(sqlite3.DatabaseError):
                storage.Database(path)
        with sqlite3.connect(path) as source:
            self.assertEqual(source.execute('PRAGMA user_version').fetchone()[0], 1)
            self.assertEqual(source.execute("SELECT count(*) FROM sqlite_master WHERE name='native_transcription_jobs'").fetchone()[0], 0)
        with storage.Database(path) as recovered:
            self.assertEqual(recovered.connection.execute('PRAGMA user_version').fetchone()[0], 4)

    def test_native_schema_is_current(self):
        subprocess.run([sys.executable, str(Path(storage.__file__).with_name('generate_database_schema.py')), '--check'], check=True)

    def test_transaction_and_nested_rollback(self):
        with self.assertRaises(ValueError):
            with self.db.transaction():
                self.db.update_settings({'output_dir': "/tmp/È l'ora"})
                raise ValueError('stop')
        self.assertEqual(self.db.settings()['output_dir'], '')
        session = self.session()
        with self.assertRaises(sqlite3.IntegrityError):
            self.db.append_utterance(session, 'MIC', 1000, 10, 'bad', 'new speaker')
        self.assertEqual(self.scalar('SELECT count(*) FROM speakers'), 0)
        self.assertEqual(self.scalar('SELECT count(*) FROM export_outbox'), 0)

    def test_speaker_session_and_channel_constraints(self):
        a, b = self.session(), self.session()
        self.db.append_utterance(a, 'MIC', 0, 1000, "L'appel d'Élodie", 'ME')
        speaker = self.scalar('SELECT id FROM speakers')
        for session, channel in ((b, 'MIC'), (a, 'SYS')):
            with self.assertRaises(sqlite3.IntegrityError):
                self.db.connection.execute('INSERT INTO utterances(session_id,speaker_id,channel,start_ms,end_ms,text) VALUES(?,?,?,?,?,?)', (session, speaker, channel, 0, 1, 'invalid'))

    def test_ai_roundtrip_retains_registration_and_routes(self):
        settings = self.ai()
        settings['accounts'] = [{'id': 'account-a', 'client_id': 'client-a', 'subject': 'same-user', 'workspace_id': 'work-a', 'email': 'a@example.invalid', 'label': 'Account A'}, {'id': 'account-b', 'client_id': 'client-b', 'subject': 'same-user', 'workspace_id': 'work-b', 'email': 'a@example.invalid', 'label': 'Account B'}]
        settings['profiles']['openai'] = {'account_id': 'account-a', 'account_label': 'Account A', 'models': [{'id': 'chat-model', 'name': 'Chat model'}], 'model': 'chat-model', 'verified_at': 200, 'welcome_pending': True}
        self.db.save_ai_settings(settings)
        loaded = self.db.load_ai_settings()
        self.assertEqual(loaded['profiles']['openrouter']['models'], settings['profiles']['openrouter']['models'])
        self.assertEqual(loaded['profiles']['openai']['model'], 'chat-model')
        self.assertEqual(loaded['accounts'], settings['accounts'])
        self.db.save_ai_settings(loaded)
        self.assertEqual(self.scalar('SELECT count(*) FROM ai_connections'), 3)
        self.assertEqual(self.scalar('SELECT count(DISTINCT oauth_client_id) FROM ai_connections WHERE auth_kind=\'chatgpt\''), 2)
        self.assertEqual(self.scalar('SELECT auto_generate FROM recap_preferences'), 1)

    def test_api_key_identity_has_no_null_duplicate_escape(self):
        self.db.save_ai_settings(self.ai())
        with self.assertRaises(sqlite3.IntegrityError):
            self.db.connection.execute("INSERT INTO ai_connections(provider_code,profile_code,auth_kind) VALUES('openrouter','default','api_key')")

    def test_unknown_setting_and_secret_metadata_rejected(self):
        for values in ({'api_key': 'never-store-this'}, {'output_dir;DROP TABLE sessions;--': 'x'}):
            with self.assertRaises(storage.DatabaseError):
                self.db.update_settings(values)
        settings = self.ai()
        settings['profiles']['openrouter']['access_token'] = 'never-store-this'
        with self.assertRaises(storage.DatabaseError):
            self.db.save_ai_settings(settings)
        self.assertNotIn('never-store-this', '\n'.join(self.db.connection.iterdump()))

    def test_catalog_refresh_does_not_change_selected_model(self):
        self.db.save_ai_settings(self.ai())
        connection = self.scalar('SELECT id FROM ai_connections')
        self.db.replace_models(connection, [{'id': 'actual/model', 'name': 'Changed label'}, {'id': 'second', 'name': 'Second'}])
        self.assertEqual(self.scalar('SELECT auto_generate FROM recap_preferences'), 1)
        self.db.replace_models(connection, [{'id': 'second', 'name': 'Second'}])
        self.assertEqual(self.scalar('SELECT model_id FROM recap_preferences'), 'actual/model')
        self.assertEqual(self.scalar('SELECT auto_generate FROM recap_preferences'), 0)
        with self.assertRaises(storage.DatabaseError):
            self.db.task_selection('recap')

    def test_disconnect_preserves_metadata_and_history(self):
        self.db.save_ai_settings(self.ai())
        session = self.session()
        connection = self.scalar('SELECT id FROM ai_connections')
        self.db.connection.execute("INSERT INTO recap_jobs(session_id,connection_id,provider_code_snapshot,model_id_snapshot,model_label_snapshot,language,input_hash,attempt,status,queued_at_ms) VALUES(?,?,'openrouter','actual/model','Original name','Italian',?,1,'queued',1000)", (session, connection, 'a' * 64))
        self.db.disconnect(connection)
        self.assertEqual(self.scalar('SELECT auto_generate FROM recap_preferences'), 0)
        self.assertEqual(self.scalar('SELECT credential_ref FROM ai_connections'), 'openrouter')
        self.db.connection.execute("DELETE FROM providers WHERE code='openrouter'")
        self.assertIsNone(self.scalar('SELECT connection_id FROM recap_jobs'))
        self.assertEqual(self.scalar('SELECT model_label_snapshot FROM recap_jobs'), 'Original name')
        self.assertIsNone(self.scalar('SELECT connection_id FROM recap_preferences'))

    def test_transcription_preferences_are_independent_and_opt_in(self):
        self.db.save_ai_settings(self.ai())
        connection = self.scalar('SELECT id FROM ai_connections')
        with self.assertRaises(sqlite3.IntegrityError):
            self.db.connection.execute("UPDATE transcription_preferences SET connection_id=?,model_id='actual/model',enabled=1", (connection,))
        self.db.connection.execute("UPDATE transcription_preferences SET connection_id=?,model_id='actual/model',enabled=1,cloud_audio_opt_in=1", (connection,))
        self.assertTrue(self.db.task_selection('transcription')['cloud_audio_opt_in'])
        self.db.disconnect(connection)
        self.assertEqual(self.scalar('SELECT enabled FROM transcription_preferences'), 0)

    def test_mac_config_backup_import_and_idempotence(self):
        config = self.root / 'config.json'
        data = json.dumps({'auto_trigger_mic': False, 'save_audio': True, 'language': 'it', 'mic_device_id': 42, 'output_dir': "/tmp/È l'ora", 'cloud_recap': True}).encode()
        config.write_bytes(data)
        (self.root / 'keywords.txt').write_text('Élodie\nAscolto\nÉlodie\n')
        self.assertTrue(self.db.import_config(config, 'macos'))
        self.assertFalse(self.db.import_config(config, 'macos'))
        self.assertEqual(config.read_bytes(), data)
        self.assertEqual(next(self.root.glob('config.json.ascolto-backup.*')).read_bytes(), data)
        settings = self.db.settings()
        self.assertEqual((settings['auto_monitoring'], settings['save_audio'], settings['mic_device_ref']), (0, 1, '42'))
        self.assertEqual(settings['output_dir'], "/tmp/È l'ora")
        self.assertEqual(self.scalar('SELECT auto_generate FROM recap_preferences'), 0)
        self.assertEqual(self.scalar('SELECT count(*) FROM keywords'), 2)
        config.write_text('{}')
        with self.assertRaises(storage.DatabaseError):
            self.db.import_config(config, 'macos')

    def test_linux_config_preserves_native_device_strings(self):
        path = self.root / 'config.ini'
        path.write_text("[ascolto]\nauto_mic_trigger=true\nsave_audio=false\nlanguage=en\nmic_device=alsa_input.device's-name\nsys_device=monitor.é\nkeywords=Needle,Whistle\nweights_path=/tmp/model.cact\nmic_debounce_ms=700\ncustom_threshold=0.87\n")
        self.db.import_config(path, 'linux')
        settings = self.db.settings()
        self.assertEqual(settings['mic_device_ref'], "alsa_input.device's-name")
        self.assertEqual(settings['sys_device_ref'], 'monitor.é')
        self.assertEqual(settings['mic_debounce_ms'], 700)
        self.assertEqual(settings['model_path'], '/tmp/model.cact')
        self.assertEqual(settings['diarizer_threshold'], '0.87')

    def test_ai_import_keeps_host_and_never_overwrites_existing(self):
        path = self.root / 'ai-providers.json'
        path.write_text(json.dumps(self.ai()))
        self.assertTrue(self.db.import_ai_settings(path))
        self.assertFalse(self.db.import_ai_settings(path))
        self.assertEqual(self.db.settings()['oauth_host_id'], 'urn:uuid:original')
        other = self.root / 'other.json'
        other.write_text(path.read_text())
        with self.assertRaises(storage.DatabaseError):
            self.db.import_ai_settings(other)

    def mac_fixture(self):
        path = self.root / '2026-10-15_10-20-30-123456_call.jsonl'
        events = [{'event': 'session_start', 'window_title': "L'appel d'Élodie", 'calendar_title': 'Planning', 'in_app': 'Meet'}, {'event': 'utterance', 'channel': 'MIC', 'speaker': 'ME', 'start_s': .125, 'end_s': 1.625, 'text': "L'azione è pronta", 'language': 'it'}, {'event': 'utterance', 'channel': 'SYS', 'speaker': 'SPEAKER_1', 'start_s': 1.75, 'end_s': 3, 'text': 'Ready'}, {'event': 'session_end', 'duration_s': 4.125}]
        path.write_text(''.join(json.dumps(event, ensure_ascii=False) + '\n' for event in events))
        path.with_suffix('.md').write_text('# Trascrizione Call\n')
        path.with_suffix('.m4a').write_bytes(b'original audio bytes')
        return path

    def test_mac_session_import_is_idempotent_and_audio_survives_delete(self):
        path = self.mac_fixture()
        originals = {p: p.read_bytes() for p in self.root.iterdir() if p.suffix in ('.md', '.jsonl', '.m4a')}
        session = self.db.import_session(path, 'Europe/Rome')
        self.assertIsNone(self.db.import_session(path.with_suffix('.md'), 'Europe/Rome'))
        self.assertEqual(self.scalar('SELECT count(*) FROM utterances'), 2)
        self.assertEqual(self.scalar('SELECT start_ms FROM utterances ORDER BY id LIMIT 1'), 125)
        self.assertEqual(self.scalar('SELECT ended_at_ms-started_at_ms FROM sessions'), 4125)
        self.assertEqual(self.scalar('SELECT count(*) FROM artifacts'), 3)
        self.assertEqual(self.scalar('SELECT count(*) FROM export_outbox'), 0)
        self.db.connection.execute('DELETE FROM sessions WHERE id=?', (session,))
        for path, data in originals.items():
            self.assertEqual(path.read_bytes(), data)
        self.assertEqual(self.scalar('SELECT count(*) FROM pragma_foreign_key_check'), 0)

    def test_linux_session_import_no_fabricated_end(self):
        directory = self.root / 'call_2026-10-15_10-30-00_17'
        directory.mkdir()
        path = directory / 'transcript.jsonl'
        path.write_text(json.dumps({'seq_id': 1, 'channel': 'SYS', 'speaker': 'SPEAKER_1', 'start_sec': .25, 'end_sec': 1.75, 'text': 'Remote speech'}) + '\n')
        path.with_suffix('.md').write_text('# Trascrizione Call\n- **Keywords**: `Needle,Whistle`\n*Sessione terminata (manual) - Interlocutori remoti rilevati: 1*\n')
        (directory / 'mic.flac').write_bytes(b'mic')
        (directory / 'sys.flac').write_bytes(b'sys')
        self.db.import_session(path, 'UTC')
        self.assertEqual(self.scalar('SELECT state FROM sessions'), 'completed')
        self.assertIsNone(self.scalar('SELECT ended_at_ms FROM sessions'))
        self.assertEqual(self.scalar('SELECT count(*) FROM artifacts'), 4)
        self.assertEqual(json.loads(self.scalar('SELECT vocabulary_snapshot_json FROM sessions')), ['Needle', 'Whistle'])

    def test_markdown_fallback_both_platforms(self):
        mac = self.root / '2026-10-15_10-30-00_call.md'
        mac.write_text('- **[00:01 - 00:03] ME** *(canale MIC · app: App, lingua: it)*: Ciao\n')
        self.db.import_session(mac, 'UTC')
        directory = self.root / 'call_2026-10-15_11-30-00_18'
        directory.mkdir()
        linux = directory / 'transcript.md'
        linux.write_text('**[00:02 - 00:04] [SPEAKER_1]**: Hello\n\n')
        self.db.import_session(linux, 'UTC')
        self.assertEqual(self.scalar('SELECT count(*) FROM utterances'), 2)

    def test_invalid_session_import_rolls_back_all_rows(self):
        path = self.mac_fixture()
        path.write_text(path.read_text() + '{invalid}\n')
        with self.assertRaises(json.JSONDecodeError):
            self.db.import_session(path, 'UTC')
        self.assertEqual(self.scalar('SELECT count(*) FROM sessions'), 0)
        self.assertEqual(self.scalar('SELECT count(*) FROM legacy_imports'), 0)

    def test_future_unknown_and_corrupt_database_never_reset(self):
        for name, sql in (('future', 'PRAGMA user_version=999'), ('unknown', 'CREATE TABLE important(value TEXT)')):
            path = self.root / (name + '.sqlite3')
            with sqlite3.connect(path) as connection:
                connection.execute(sql)
            before = path.read_bytes()
            with self.assertRaises(storage.DatabaseError):
                storage.Database(path)
            self.assertEqual(path.read_bytes(), before)
        path = self.root / 'corrupt.sqlite3'
        path.write_bytes(b'this is not a database')
        with self.assertRaises(sqlite3.DatabaseError):
            storage.Database(path)
        self.assertEqual(path.read_bytes(), b'this is not a database')

    def test_multiwriter_wait_and_bounded_busy(self):
        other = storage.Database(self.path, 50)
        try:
            with self.db.transaction():
                before = time.monotonic()
                with self.assertRaises(sqlite3.OperationalError):
                    other.update_settings({'output_dir': 'must rollback'})
                self.assertLess(time.monotonic() - before, .75)
            self.assertEqual(other.settings()['output_dir'], '')
        finally:
            other.close()
        failures = []
        def write():
            try:
                with storage.Database(self.path) as database:
                    database.update_settings({'output_dir': "l'ultimo"})
            except Exception as error:
                failures.append(error)
        with self.db.transaction():
            thread = threading.Thread(target=write)
            thread.start()
            time.sleep(.1)
        thread.join()
        self.assertEqual(failures, [])
        self.assertEqual(self.db.settings()['output_dir'], "l'ultimo")

    def test_images_and_corrections_round_trip_through_the_folder(self):
        session = self.session()
        self.db.append_utterance(session, 'SYS', 1000, 2000, 'Fixed text', 'SPEAKER_1')
        self.db.append_utterance(session, 'SYS', 5000, 6000, 'Later', 'SPEAKER_1')
        shots = self.root / 'Screenshots'
        shots.mkdir()
        (shots / 'Shot one.png').write_bytes(b'png')
        turn = self.scalar("SELECT id FROM utterances WHERE text='Fixed text'")
        with self.db.transaction():
            self.db.connection.execute("INSERT INTO call_images(session_id,path,offset_ms,source,created_at_ms) VALUES(?,?,3456,'screenshot',1)", (session, str((shots / 'Shot one.png').resolve())))
            self.db.connection.execute("INSERT INTO utterance_edits(utterance_id,session_id,field,before_value,after_value,author,at_ms) VALUES(?,?,'text','Fixd text','Fixed text','user',7)", (turn, session))
            self.db.connection.execute('INSERT INTO export_outbox(session_id,updated_at_ms) VALUES(?,1) ON CONFLICT(session_id) DO UPDATE SET revision=revision+1', (session,))
        md, jsonl = self.root / '2026-10-15_10-20-30_call.md', self.root / '2026-10-15_10-20-30_call.jsonl'
        self.assertTrue(self.db.publish_exports(session, md, jsonl))
        text = md.read_text()
        self.assertLess(text.index('Fixed text'), text.index('![00:00:03.456](<Screenshots/Shot one.png>)'))
        self.assertLess(text.index('Shot one.png'), text.index('Later'))
        history = md.with_name(md.stem + '-edits.jsonl').read_text()
        self.assertIn('"before":"Fixd text"', history)
        with storage.Database(self.root / 'imported.sqlite3') as imported:
            imported_session = imported.import_session(jsonl, 'UTC')
            connection = imported.connection
            self.assertEqual(connection.execute('SELECT offset_ms FROM call_images WHERE session_id=?', (imported_session,)).fetchone()[0], 3456)
            self.assertEqual(connection.execute('SELECT before_value,author FROM utterance_edits').fetchone()[:], ('Fixd text', 'user'))
            self.assertEqual(connection.execute('SELECT u.text FROM utterance_edits e JOIN utterances u ON u.id=e.utterance_id').fetchone()[0], 'Fixed text')

    def test_flat_calls_share_imported_image_but_keep_independent_edit_histories(self):
        shared = self.root / 'shared.png'
        shared.write_bytes(b'original')
        unrelated = self.root / 'transcript-edits.jsonl'
        unrelated.write_bytes(b'unrelated file')
        calls = []
        for hour in ('10', '11'):
            session = self.session()
            turn = self.db.append_utterance(session, 'MIC', 1000, 2000, hour, 'ME')
            md = self.root / f'2026-10-15_{hour}-20-30_call.md'
            self.db.connection.execute("INSERT INTO call_images(session_id,path,offset_ms,source,created_at_ms) VALUES(?,?,1000,'dropped',1)", (session, str(shared)))
            calls.append((session, turn, md, hour))
            self.db.publish_exports(session, md, md.with_suffix('.jsonl'))
            self.db.connection.execute("INSERT INTO utterance_edits(utterance_id,session_id,field,before_value,after_value,author,at_ms) VALUES(?,?,'text',?,?,'user',1)", (turn, session, 'old-' + hour, hour))
        for session, turn, md, hour in calls + list(reversed(calls)):
            self.db.connection.execute('INSERT INTO export_outbox(session_id,updated_at_ms) VALUES(?,1)', (session,))
            self.db.publish_exports(session, md, md.with_suffix('.jsonl'))
        self.assertEqual(unrelated.read_bytes(), b'unrelated file')
        with storage.Database(self.root / 'reader.sqlite3') as db:
            for session, turn, md, hour in reversed(calls):
                self.assertIn('old-' + hour, md.with_name(md.stem + '-edits.jsonl').read_text())
                imported = db.import_session(md)
                self.assertEqual(db.connection.execute('SELECT before_value FROM utterance_edits WHERE session_id=?', (imported,)).fetchone()[0], 'old-' + hour)
            refs = list(db.connection.execute('SELECT path, external_source FROM call_images'))
            self.assertEqual([tuple(row) for row in refs], [(str(shared.resolve()), 1)] * 2)

    def test_first_history_publication_retries_without_claiming_replaced_or_unregistered_files(self):
        session = self.session()
        turn = self.db.append_utterance(session, 'MIC', 0, 100, 'fixed', 'ME')
        self.db.connection.execute("INSERT INTO utterance_edits(utterance_id,session_id,field,before_value,after_value,author,at_ms) VALUES(?,?,'text','old','fixed','user',1)", (turn, session))
        md = self.root / 'flat.md'
        self.db.connection.execute("CREATE TRIGGER reject_registration BEFORE INSERT ON call_aux_files BEGIN SELECT RAISE(ABORT,'pending'); END")
        for _ in range(2):
            with self.assertRaises(sqlite3.IntegrityError):
                self.db.publish_exports(session, md, md.with_suffix('.jsonl'))
            self.assertEqual(list(self.root.glob('flat-edits*.jsonl')), [])
        self.db.connection.execute('DROP TRIGGER reject_registration')
        self.db.publish_exports(session, md, md.with_suffix('.jsonl'))
        registered = Path(self.scalar("SELECT path FROM call_aux_files WHERE kind='edit_history'"))
        self.db.connection.execute("INSERT INTO utterance_edits(utterance_id,session_id,field,before_value,after_value,author,at_ms) VALUES(?,?,'text','fixed','second','user',2)", (turn, session))
        self.db.connection.execute('INSERT INTO export_outbox(session_id,updated_at_ms) VALUES(?,1)', (session,))
        self.db.publish_exports(session, md, md.with_suffix('.jsonl'))
        original = registered.read_bytes()
        first_line = self.db.edit_history(session)[0]
        def interrupted():
            yield first_line
            raise OSError('history write interrupted')
        self.db.connection.execute('INSERT INTO export_outbox(session_id,updated_at_ms) VALUES(?,1)', (session,))
        with patch.object(self.db, 'edit_history', return_value=interrupted()):
            with self.assertRaises(OSError):
                self.db.publish_exports(session, md, md.with_suffix('.jsonl'))
        self.assertEqual(registered.read_bytes(), original)
        self.db.publish_exports(session, md, md.with_suffix('.jsonl'))
        replacement = self.root / 'replacement.tmp'
        replacement.write_bytes(b'unknown')
        replacement.replace(registered)
        self.db.connection.execute('INSERT INTO export_outbox(session_id,updated_at_ms) VALUES(?,1)', (session,))
        self.db.publish_exports(session, md, md.with_suffix('.jsonl'))
        self.assertEqual(registered.read_bytes(), b'unknown')
        new_path = Path(self.scalar("SELECT path FROM call_aux_files WHERE kind='edit_history'"))
        self.assertNotEqual(registered, new_path)
        self.assertIn('fixed', new_path.read_text())

    def test_export_crash_recovery_and_no_audio_changes(self):
        session = self.session()
        self.db.append_utterance(session, 'MIC', 0, 1000, "C'è una voce", 'ME')
        md, jsonl = self.root / 'new.md', self.root / 'new.jsonl'
        real = storage._atomic_text
        def fail_second(path, text):
            if path == jsonl.resolve():
                raise OSError('simulated publication failure')
            real(path, text)
        with patch.object(storage, '_atomic_text', side_effect=fail_second):
            with self.assertRaises(OSError):
                self.db.publish_exports(session, md, jsonl)
        self.assertEqual(self.scalar('SELECT count(*) FROM export_outbox'), 1)
        self.assertTrue(self.db.publish_exports(session, md, jsonl))
        self.assertIn("C'è una voce", md.read_text())
        self.assertEqual(json.loads(jsonl.read_text().splitlines()[1])['end_sec'], 1)
        self.assertEqual(self.scalar('SELECT count(*) FROM export_outbox'), 0)
        self.assertEqual(self.scalar('SELECT count(*) FROM artifacts WHERE sha256 IS NOT NULL'), 2)

    def test_export_recovery_updates_registered_paths_through_directory_alias(self):
        session = self.session()
        self.db.append_utterance(session, 'SYS', 0, 1000, 'Published words', 'SPEAKER_1')
        archive = self.root / 'archive'
        archive.mkdir()
        alias = self.root / 'linked-archive'
        alias.symlink_to(archive, target_is_directory=True)
        for kind, file in (('transcript_md', 'call.md'), ('transcript_jsonl', 'call.jsonl')):
            self.db.connection.execute(
                "INSERT INTO artifacts(session_id,kind,path,state,created_at_ms) VALUES(?,?,?,'pending',0)",
                (session, kind, str(alias/file)))
        self.db.publish_exports(session, alias/'call.md', alias/'call.jsonl')
        rows = list(self.db.connection.execute("SELECT path,state,sha256 FROM artifacts WHERE session_id=?", (session,)))
        self.assertEqual({row['path'] for row in rows}, {str(alias/'call.md'), str(alias/'call.jsonl')})
        for row in rows:
            self.assertEqual(row['state'], 'ready')
            self.assertIn('Published words', Path(row['path']).read_text())
            self.assertEqual(row['sha256'], hashlib.sha256(Path(row['path']).read_bytes()).hexdigest())

    def test_integer_offsets_reject_floating_point(self):
        session = self.session()
        with self.assertRaises(sqlite3.IntegrityError):
            self.db.connection.execute("INSERT INTO utterances(session_id,channel,start_ms,end_ms,text) VALUES(?,'MIC',0.5,1,'invalid')", (session,))

    def test_export_publisher_serializes_concurrent_transcript_writer(self):
        session = self.session()
        self.db.append_utterance(session, 'MIC', 0, 1000, 'First', 'ME')
        md, jsonl = self.root / 'serial.md', self.root / 'serial.jsonl'
        started, done = threading.Event(), threading.Event()
        failures = []
        def append():
            started.set()
            try:
                with storage.Database(self.path) as database:
                    database.append_utterance(session, 'SYS', 1000, 2000, 'Second', 'SPEAKER_1')
            except Exception as error:
                failures.append(error)
            finally:
                done.set()
        real = storage._atomic_text
        worker = None
        def during_publish(path, text):
            nonlocal worker
            if worker is None:
                worker = threading.Thread(target=append)
                worker.start()
                self.assertTrue(started.wait(1))
                time.sleep(.05)
                self.assertFalse(done.is_set())
            real(path, text)
        with patch.object(storage, '_atomic_text', side_effect=during_publish):
            self.db.publish_exports(session, md, jsonl)
        worker.join()
        self.assertEqual(failures, [])
        self.assertEqual(self.scalar('SELECT count(*) FROM export_outbox'), 1)
        self.db.publish_exports(session, md, jsonl)
        self.assertIn('Second', md.read_text())
        self.assertEqual(self.scalar('SELECT count(*) FROM export_outbox'), 0)


    def test_job_adapter_snapshots_attempts_errors_and_artifacts(self):
        self.db.save_ai_settings(self.ai())
        session = self.session()
        connection = self.scalar('SELECT id FROM ai_connections')
        first = self.db.enqueue_job('recap', session, connection, 'actual/model', 'Italian', 'a' * 64, 1000)
        second = self.db.enqueue_job('recap', session, connection, 'actual/model', 'Italian', 'a' * 64, 1000)
        transcribe = self.db.enqueue_job('transcription', session, connection, 'actual/model', 'auto', 'b' * 64, 1000)
        self.assertEqual(self.scalar('SELECT attempt FROM recap_jobs WHERE id=?', (second,)), 2)
        self.assertEqual(self.scalar('SELECT attempt FROM recap_jobs WHERE id=?', (transcribe,)), 1)
        self.db.update_job(first, 'validating', at_ms=1100)
        self.db.update_job(first, 'running', at_ms=1200)
        with self.assertRaises(sqlite3.IntegrityError):
            self.db.update_job(first, 'failed', 'Bearer secret token', 1300)
        self.db.update_job(first, 'completed', at_ms=1400)
        artifact = self.db.register_artifact(session, 'recap_md', self.root / 'recap.md', first, sha256='c' * 64)
        self.assertGreater(artifact, 0)
        with self.assertRaises(storage.DatabaseError):
            self.db.update_job(first, 'running', at_ms=1500)
        self.db.connection.execute('DELETE FROM recap_jobs WHERE id=?', (first,))
        self.assertIsNone(self.scalar('SELECT recap_job_id FROM artifacts WHERE id=?', (artifact,)))


    def test_artifact_cross_call_job_rejected(self):
        self.db.save_ai_settings(self.ai())
        a, b = self.session(), self.session()
        connection = self.scalar('SELECT id FROM ai_connections')
        job = self.db.connection.execute("INSERT INTO recap_jobs(session_id,connection_id,provider_code_snapshot,model_id_snapshot,model_label_snapshot,language,input_hash,attempt,status,queued_at_ms) VALUES(?,?,'openrouter','actual/model','Original name','Italian',?,1,'queued',1000)", (a, connection, 'a' * 64)).lastrowid
        with self.assertRaises(sqlite3.IntegrityError):
            self.db.connection.execute("INSERT INTO artifacts(session_id,recap_job_id,kind,path,state,created_at_ms) VALUES(?,?,'recap_md','wrong.md','ready',1000)", (b, job))

    def test_import_folder_layouts_duplicate_corrupt_and_changed(self):
        import_dir = self.root / 'archive-import'
        import_dir.mkdir()
        # 1. macOS flat layout (reusing mac_fixture pattern)
        mac_src = self.mac_fixture()
        mac_path = import_dir / mac_src.name
        mac_path.write_bytes(mac_src.read_bytes())
        mac_path.with_suffix('.md').write_bytes(mac_src.with_suffix('.md').read_bytes())
        mac_path.with_suffix('.m4a').write_bytes(mac_src.with_suffix('.m4a').read_bytes())
        # 2. new Data/ layout
        new_call = import_dir / '2026-10-16_09-00-00_team-sync'
        (new_call / 'Data').mkdir(parents=True)
        (new_call / 'Audio').mkdir()
        new_jsonl = new_call / 'Data' / 'transcript.jsonl'
        new_jsonl.write_text(
            json.dumps({'event': 'session_start', 'capture_backend': 'coreaudio', 'window_title': 'Team Sync'}) + '\n' +
            json.dumps({'event': 'utterance', 'channel': 'MIC', 'speaker': 'ME', 'start_s': 0.5, 'end_s': 2.0, 'text': 'New layout turn'}) + '\n' +
            json.dumps({'event': 'session_end', 'duration_s': 3.0}) + '\n'
        )
        (new_call / 'transcript.md').write_text('# Call\n')
        (new_call / 'Audio' / 'recording.m4a').write_bytes(b'new-layout-audio')
        # 3. Linux layout
        linux_call = import_dir / 'call_2026-10-15_10-30-00_17'
        linux_call.mkdir()
        linux_jsonl = linux_call / 'transcript.jsonl'
        linux_jsonl.write_text(json.dumps({'seq_id': 1, 'channel': 'SYS', 'speaker': 'SPEAKER_1', 'start_sec': 0.25, 'end_sec': 1.75, 'text': 'Linux speech'}) + '\n')
        (linux_call / 'transcript.md').write_text('*Sessione terminata (manual) - Interlocutori remoti rilevati: 1*\n')
        (linux_call / 'mic.flac').write_bytes(b'mic-bytes')
        (linux_call / 'sys.flac').write_bytes(b'sys-bytes')
        # 4. Corrupt JSONL (must fail individually without aborting valid sessions)
        corrupt = import_dir / '2026-10-17_12-00-00_call.jsonl'
        corrupt.write_text('{"event":"session_start"}\n{not valid json\n')

        originals = {p: p.read_bytes() for p in (mac_path, new_jsonl, linux_jsonl, mac_path.with_suffix('.m4a'))}
        summary = storage.import_folder(self.db, import_dir, None, legacy_timezone='UTC')
        self.assertEqual(summary['imported'], 3)
        self.assertEqual(summary['already_present'], 0)
        self.assertEqual(len(summary['failed']), 1)
        self.assertEqual(Path(summary['failed'][0]['path']).resolve(), corrupt.resolve())
        self.assertTrue(summary['failed'][0]['reason'])
        self.assertEqual(self.scalar('SELECT count(*) FROM sessions'), 3)
        self.assertEqual(self.scalar('SELECT count(*) FROM utterances'), 4)
        for path, data in originals.items():
            self.assertEqual(path.read_bytes(), data)
        # Artifacts keep their own original paths (no copying).
        artifact_paths = {r[0] for r in self.db.connection.execute('SELECT path FROM artifacts')}
        self.assertIn(str(mac_path.resolve()), artifact_paths)
        self.assertIn(str(new_jsonl.resolve()), artifact_paths)
        self.assertIn(str(linux_jsonl.resolve()), artifact_paths)

        # Duplicate import without corrupt file => all already_present.
        corrupt.unlink()
        duplicate = storage.import_folder(self.db, import_dir, None, legacy_timezone='UTC')
        self.assertEqual(duplicate, {'imported': 0, 'already_present': 3, 'failed': []})

        # Changed source must be reported as failed without overwriting DB history.
        mac_path.write_text(mac_path.read_text() + json.dumps({'event': 'utterance', 'channel': 'MIC', 'speaker': 'ME', 'start_s': 3.2, 'end_s': 3.5, 'text': 'Edited'}) + '\n')
        changed = storage.import_folder(self.db, import_dir, None, legacy_timezone='UTC')
        self.assertEqual(changed['imported'], 0)
        self.assertEqual(changed['already_present'], 2)
        self.assertEqual(len(changed['failed']), 1)
        self.assertEqual(changed['failed'][0]['reason'], 'changed since import; needs reconciliation')
        self.assertEqual(self.scalar('SELECT count(*) FROM utterances'), 4)

    def test_import_folder_other_user_home_missing_audio_and_platform_scope(self):
        other_dir = self.root / 'other-user-archive'
        other_dir.mkdir()
        mac_other = other_dir / '2026-10-18_11-00-00_call.jsonl'
        missing_audio = '/Users/someoneelse/Documents/Ascolto/2026-10-18_11-00-00_call.m4a'
        mac_other.write_text(
            json.dumps({'event': 'session_start', 'window_title': 'Cross user call'}) + '\n' +
            json.dumps({'event': 'utterance', 'channel': 'MIC', 'speaker': 'ME', 'start_s': 0.1, 'end_s': 1.2, 'text': 'Transcript preserved'}) + '\n' +
            json.dumps({'event': 'session_end', 'duration_s': 2.0, 'audio_m4a': missing_audio}) + '\n'
        )
        linux_other = other_dir / 'call_2026-10-18_12-00-00_2'
        linux_other.mkdir()
        (linux_other / 'transcript.jsonl').write_text(json.dumps({'channel': 'SYS', 'speaker': 'SPEAKER_1', 'start_sec': 0.0, 'end_sec': 1.0, 'text': 'Ignored for macos scope'}) + '\n')

        summary = storage.import_folder(self.db, other_dir, 'macos', legacy_timezone='UTC')
        self.assertEqual(summary['imported'], 1)
        self.assertEqual(summary['already_present'], 0)
        self.assertEqual(summary['failed'], [])
        self.assertEqual(len(summary.get('warnings', [])), 1)
        self.assertEqual(summary['warnings'][0]['audio_path'], missing_audio)
        self.assertEqual(self.scalar('SELECT count(*) FROM sessions'), 1)
        self.assertEqual(self.scalar('SELECT text FROM utterances'), 'Transcript preserved')
        self.assertEqual(self.scalar("SELECT count(*) FROM artifacts WHERE kind LIKE 'audio_%'"), 0)

    def test_runtime_import_folder_cli_and_bootstrap_patterns(self):
        cfg_dir = self.root / 'cfg'
        cfg_dir.mkdir()
        archive_dir = self.root / 'runtime-archive'
        archive_dir.mkdir()
        config_path = cfg_dir / 'config.json'
        config_path.write_text(json.dumps({'output_dir': str(archive_dir)}))
        mac_call = archive_dir / '2026-10-19_10-00-00_call.jsonl'
        mac_call.write_text(
            json.dumps({'event': 'utterance', 'channel': 'MIC', 'speaker': 'ME', 'start_s': 0.0, 'end_s': 1.0, 'text': 'Bootstrapped'}) + '\n' +
            json.dumps({'event': 'session_end', 'duration_s': 1.5}) + '\n'
        )
        linux_call = archive_dir / 'call_2026-10-19_11-00-00_1'
        linux_call.mkdir()
        (linux_call / 'transcript.jsonl').write_text(json.dumps({'channel': 'SYS', 'speaker': 'SPEAKER_1', 'start_sec': 0.0, 'end_sec': 1.0, 'text': 'Linux call'}) + '\n')

        # Bootstrap on macOS adopts only macOS + Data/ patterns, keeping identical behavior.
        ascolto_runtime.bootstrap(config_path, 'macos')
        with storage.Database(cfg_dir / 'ascolto.sqlite3') as db:
            self.assertEqual(db.connection.execute('SELECT count(*) FROM sessions').fetchone()[0], 1)

        # CLI import-folder prints one JSON summary line on stdout.
        extra_dir = self.root / 'extra-folder'
        extra_dir.mkdir()
        new_call = extra_dir / '2026-10-20_08-30-00_sync'
        (new_call / 'Data').mkdir(parents=True)
        (new_call / 'Data' / 'transcript.jsonl').write_text(
            json.dumps({'event': 'utterance', 'channel': 'MIC', 'speaker': 'ME', 'start_s': 0.0, 'end_s': 1.0, 'text': 'CLI imported'}) + '\n' +
            json.dumps({'event': 'session_end', 'duration_s': 1.5}) + '\n'
        )
        completed = subprocess.run(
            [sys.executable, str(Path(storage.__file__).with_name('ascolto_runtime.py')),
             'import-folder', '--config', str(config_path), '--folder', str(extra_dir), '--platform', 'macos'],
            capture_output=True, text=True, check=True
        )
        lines = [line for line in completed.stdout.splitlines() if line.strip()]
        self.assertEqual(len(lines), 1)
        payload = json.loads(lines[0])
        self.assertTrue(payload['ok'])
        self.assertEqual(payload['result'], {'imported': 1, 'already_present': 0, 'failed': []})
        with storage.Database(cfg_dir / 'ascolto.sqlite3') as db:
            self.assertEqual(db.connection.execute('SELECT count(*) FROM sessions').fetchone()[0], 2)


if __name__ == '__main__':
    unittest.main()
