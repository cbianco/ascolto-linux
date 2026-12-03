#define _DARWIN_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#include "ascolto.h"
#include "ascolto/deferred_store.h"
#include "ascolto/deferred.h"
#include <math.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

extern int ascolto_deferred_process_job(ascolto_live_app_t *,ascolto_deferred_store_t *,const ascolto_deferred_job_t *,bool (*)(void *),void *);
extern void ascolto_deferred_finalize_job(ascolto_live_app_t *,const ascolto_deferred_job_t *);
static int checks, asr_calls, begin_calls, fail_call, stop_after, mutated, archive_calls;
static const char *mutate_path;
static bool authority_fixture;
static bool complete_fixture;
static bool echo_fixture;
static bool pause_fixture;
static int fixture_samples = 170 * ASCOLTO_FRAME_SAMPLES;
static float *expected_pcm[2];
static int expected_count;
#define CHECK(x) do { if(!(x)) { fprintf(stderr,"Failed at %d: %s\n",__LINE__,#x); abort(); } checks++; } while(0)
static void check_paused_chunk(const float *pcm,int n) {
    CHECK(n==4*ASCOLTO_SAMPLE_RATE);
    if(asr_calls%2) {
        for(int i=ASCOLTO_SAMPLE_RATE;i<3*ASCOLTO_SAMPLE_RATE;i++)CHECK(pcm[i]==0);
        CHECK(pcm[4000]!=0&&pcm[3*ASCOLTO_SAMPLE_RATE+4000]!=0);
    } else {
        float peak=0;
        for(int i=ASCOLTO_SAMPLE_RATE+800;i<3*ASCOLTO_SAMPLE_RATE-800;i++){
            float value=fabsf(pcm[i]);if(value>peak)peak=value;
        }
        float tail=0;
        for(int i=2*ASCOLTO_SAMPLE_RATE+800;i<3*ASCOLTO_SAMPLE_RATE-800;i++){
            float value=fabsf(pcm[i]);if(value>tail)tail=value;
        }
        /* The filter's boundary transient decays; no paused tone survives. */
        CHECK(peak<.06f&&tail<.001f);
    }
}

/* All PCM transport, native diarization, capture lifecycle, chunk
 * checkpointing and exports are production code. Only model/hardware/cloud calls
 * are replaced; no weights, microphone, service or external account is used. */
ascolto_local_models_t *ascolto_local_models_create(const char *path) { (void)path; return (void*)1; }
void ascolto_local_models_destroy(ascolto_local_models_t *models) { (void)models; }
void ascolto_local_models_snapshot(ascolto_local_models_t *models,ascolto_local_models_snapshot_t *snapshot) {
    (void)models; memset(snapshot,0,sizeof(*snapshot)); snprintf(snapshot->selected,sizeof(snapshot->selected),"fixture-model");
}
int ascolto_local_stt_begin(ascolto_local_models_t *models,ascolto_local_stt_t *session) { (void)models;(void)session;begin_calls++;return -1; }
void ascolto_local_stt_end(ascolto_local_models_t *models,ascolto_local_stt_t *session) { (void)models;(void)session; }
/* Live refinement is not exercised here: its private model session fails
 * exactly like the post-call begin stub. */
int ascolto_local_stt_open_private(ascolto_local_models_t *models,ascolto_local_stt_t *session,const char *id,char *error,size_t error_cap) {
    (void)models;(void)session;(void)id;if(error&&error_cap)error[0]=0;return -1;
}
void ascolto_local_stt_close_private(ascolto_local_models_t *models,ascolto_local_stt_t *session) { (void)models;(void)session; }
bool ascolto_local_stt_has_words(const ascolto_local_stt_t *session) { (void)session;return false; }
int ascolto_local_stt_transcribe_words(ascolto_local_models_t *models,ascolto_local_stt_t *session,const float *pcm,int count,const char *language,const char *keywords,ascolto_stt_text_t *out,ascolto_stt_word_t *words,int words_cap,int *word_count) {
    (void)models;(void)session;(void)pcm;(void)count;(void)language;(void)keywords;(void)out;(void)words;(void)words_cap;
    if(word_count)*word_count=0;return -1;
}
int ascolto_local_stt_transcribe(ascolto_local_models_t *models,ascolto_local_stt_t *session,const float *pcm,int count,const char *language,const char *keywords,ascolto_stt_text_t *out) {
    (void)models;(void)session;(void)language;(void)keywords;
    asr_calls++; if(asr_calls==fail_call)return -1;
    if(pause_fixture) { check_paused_chunk(pcm,count); memset(out,0,sizeof(*out)); return 0; }
    if(echo_fixture) {
        int offset=((asr_calls-1)/2)*ASCOLTO_TRANSCRIPTION_CHUNK_SECONDS*ASCOLTO_SAMPLE_RATE;
        int remaining=expected_count-offset;
        int expected=remaining>ASCOLTO_TRANSCRIPTION_CHUNK_SECONDS*ASCOLTO_SAMPLE_RATE?
            ASCOLTO_TRANSCRIPTION_CHUNK_SECONDS*ASCOLTO_SAMPLE_RATE:remaining;
        CHECK(asr_calls<=6);CHECK(count==expected);
        if(asr_calls%2) CHECK(!memcmp(pcm,expected_pcm[ASCOLTO_CHANNEL_SYS]+offset,(size_t)count*sizeof(float)));
        else if(asr_calls==2) {
            double raw=0,clean=0,dot=0,local=0;
            for(int i=ASCOLTO_SAMPLE_RATE;i<2*ASCOLTO_SAMPLE_RATE;i++) {
                raw+=expected_pcm[ASCOLTO_CHANNEL_MIC][i]*expected_pcm[ASCOLTO_CHANNEL_MIC][i];
                clean+=pcm[i]*pcm[i];
            }
            CHECK(clean<raw*.02);
            for(int i=3*ASCOLTO_SAMPLE_RATE;i<4*ASCOLTO_SAMPLE_RATE;i++) {
                float near=.004f*sinf(i*.31f);dot+=pcm[i]*near;local+=near*near;
            }
            CHECK(dot/local>.65);
        }
        if(asr_calls==6)CHECK(fabsf(pcm[count-1])>.001f);
        snprintf(out->text,sizeof(out->text),"%s",asr_calls%2?"Remote fixture statement.":"Hello. Yes, yes, yes. Quiet local reply.");
        snprintf(out->language,sizeof(out->language),"en");return 0;
    }
    if(complete_fixture) {
        int chunk = (asr_calls - 1) / 2;
        int offset = chunk * ASCOLTO_TRANSCRIPTION_CHUNK_SECONDS * ASCOLTO_SAMPLE_RATE;
        int remaining = expected_count - offset;
        int expected = remaining > ASCOLTO_TRANSCRIPTION_CHUNK_SECONDS * ASCOLTO_SAMPLE_RATE
            ? ASCOLTO_TRANSCRIPTION_CHUNK_SECONDS * ASCOLTO_SAMPLE_RATE : remaining;
        CHECK(asr_calls<=6);CHECK(count==expected);
        CHECK(!memcmp(pcm,expected_pcm[asr_calls%2?ASCOLTO_CHANNEL_SYS:ASCOLTO_CHANNEL_MIC]+offset,(size_t)count*sizeof(float)));
        memset(out,0,sizeof(*out));return 0;
    }
    if(authority_fixture) {
        CHECK(asr_calls<=2);CHECK(count==expected_count);
        CHECK(!memcmp(pcm,expected_pcm[asr_calls==1?ASCOLTO_CHANNEL_SYS:ASCOLTO_CHANNEL_MIC],(size_t)count*sizeof(float)));
        snprintf(out->text,sizeof(out->text),"%s",asr_calls==1?"Sì, sì, sì, sì, sì, poi tieni premuto L.":"Buongiorno.");
        snprintf(out->language,sizeof(out->language),"it");return 0;
    }
    snprintf(out->text,sizeof(out->text),"Synthetic remote statement %d.",asr_calls==1?1:2); snprintf(out->language,sizeof(out->language),"en");return 0;
}
int ascolto_whistle_transcribe(ascolto_whistle_t *w,const float *pcm,int n,const char *lang,const char *kw,bool words,ascolto_transcript_result_t *out) {
    (void)w;(void)lang;(void)kw;(void)words;
    if(pause_fixture) { check_paused_chunk(pcm,n); memset(out,0,sizeof(*out)); return 0; }
    abort();
}
int ascolto_whistle_embed_frames(ascolto_whistle_t *w,const float *pcm,int n,float **out,int *frames) {
    (void)w;(void)pcm;(void)n;*out=NULL;*frames=0;return 0;
}
void ascolto_macos_capture_finish_session(ascolto_macos_capture_t *capture,uint64_t generation) { (void)capture;(void)generation; }
int ascolto_macos_default_mic_status(ascolto_macos_device_info_t *info) { (void)info;return -1; }
bool ascolto_macos_query_audio_apps(char *in,size_t icap,char *out,size_t ocap) { (void)in;(void)icap;(void)out;(void)ocap;return false; }
void ascolto_diagnostic(const char *format,...) { (void)format; }
void ascolto_deferred_wake(ascolto_deferred_worker_t *worker) { (void)worker; }
void ascolto_deferred_stop(ascolto_deferred_worker_t *worker) { (void)worker; }
void ascolto_archive_wait(void) {}
int ascolto_archive_finalize(const ascolto_config_t *config,const char *mic,const char *sys,const char *archive,const char *md) {
    (void)config;(void)mic;(void)sys;(void)archive;(void)md;archive_calls++;return -1;
}
static bool stop_replay(void *context) {
    (void)context;
    if(mutate_path&&!mutated&&asr_calls>0) {
        FILE *source=fopen(mutate_path,"r+b");CHECK(source);float value=.42f;CHECK(fwrite(&value,sizeof(value),1,source)==1);CHECK(!fclose(source));mutated=1;
    }
    return stop_after>0&&asr_calls>=stop_after;
}
static int scalar(ascolto_deferred_store_t *store,const char *query) {
    sqlite3_stmt *s=NULL;CHECK(!sqlite3_prepare_v2(ascolto_db_sqlite(ascolto_deferred_store_database(store)),query,-1,&s,NULL));CHECK(sqlite3_step(s)==SQLITE_ROW);int value=sqlite3_column_int(s,0);sqlite3_finalize(s);return value;
}
static int scalar_id(ascolto_deferred_store_t *store,const char *query,int64_t id) {
    sqlite3_stmt *s=NULL;CHECK(!sqlite3_prepare_v2(ascolto_db_sqlite(ascolto_deferred_store_database(store)),query,-1,&s,NULL));CHECK(!sqlite3_bind_int64(s,1,id));CHECK(sqlite3_step(s)==SQLITE_ROW);int value=sqlite3_column_int(s,0);sqlite3_finalize(s);return value;
}
static void reset_engine(ascolto_live_app_t *app) { app->local_stt.context=(void*)1;snprintf(app->local_stt.id,sizeof(app->local_stt.id),"fixture-model"); }
static void capture_fixture(ascolto_live_app_t *app) {
    CHECK(!ascolto_live_app_start_session(app,true));
    float sys[ASCOLTO_FRAME_SAMPLES],mic[ASCOLTO_FRAME_SAMPLES]={0};
    if(pause_fixture) {
        /* A loud paused tone between two audible segments: the consumer must
         * receive equal-duration silence, not the captured interval. */
        for(int position=0;position<fixture_samples;position+=ASCOLTO_FRAME_SAMPLES) {
            int count=fixture_samples-position>ASCOLTO_FRAME_SAMPLES?ASCOLTO_FRAME_SAMPLES:fixture_samples-position;
            if(position==ASCOLTO_SAMPLE_RATE)ascolto_live_app_set_paused(app,true);
            if(position==3*ASCOLTO_SAMPLE_RATE)ascolto_live_app_set_paused(app,false);
            float hz=position<ASCOLTO_SAMPLE_RATE?220.f:position<3*ASCOLTO_SAMPLE_RATE?880.f:330.f;
            for(int i=0;i<count;i++)
                sys[i]=mic[i]=.5f*sinf(2.f*3.14159265358979323846f*hz*(position+i)/ASCOLTO_SAMPLE_RATE);
            ascolto_live_app_feed_audio(app,ASCOLTO_CHANNEL_SYS,sys,count);
            ascolto_live_app_feed_audio(app,ASCOLTO_CHANNEL_MIC,mic,count);
        }
        CHECK(!app->session_paused);
        CHECK(!ascolto_live_app_stop_session(app));CHECK(!app->files.storage_error);
        return;
    }
    for(int position=0;position<fixture_samples;position+=ASCOLTO_FRAME_SAMPLES) {
        int frame=position/ASCOLTO_FRAME_SAMPLES;
        int count=fixture_samples-position>ASCOLTO_FRAME_SAMPLES?ASCOLTO_FRAME_SAMPLES:fixture_samples-position;
        bool voiced=frame<50||(frame>=80&&frame<130);
        for(int i=0;i<ASCOLTO_FRAME_SAMPLES;i++) {
            sys[i]=voiced?.10f*sinf(2.f*3.14159265358979323846f*(frame<80?220.f:330.f)*(frame*ASCOLTO_FRAME_SAMPLES+i)/ASCOLTO_SAMPLE_RATE):0;
            mic[i]=authority_fixture?.001f*cosf((float)(frame*ASCOLTO_FRAME_SAMPLES+i)/12):0;
            if(echo_fixture) {
                int sample=position+i;
                /* A reproducible broadband reference and delayed acoustic path. */
                uint32_t random=(uint32_t)sample*747796405u+2891336453u;
                random=((random>>((random>>28)+4))^random)*277803737u;
                random=(random>>22)^random;
                sys[i]=sample<35*ASCOLTO_SAMPLE_RATE?((float)(random>>8)/16777216-.5f)*.3f:0;
                int delayed=sample-480;
                random=(uint32_t)delayed*747796405u+2891336453u;
                random=((random>>((random>>28)+4))^random)*277803737u;
                random=(random>>22)^random;
                mic[i]=delayed>=0&&delayed<35*ASCOLTO_SAMPLE_RATE?((float)(random>>8)/16777216-.5f)*.18f:0;
                if(sample>=2*ASCOLTO_SAMPLE_RATE)mic[i]+=(sample<4*ASCOLTO_SAMPLE_RATE?.004f:.04f)*sinf(sample*.31f);
            }
        }
        ascolto_live_app_feed_audio(app,ASCOLTO_CHANNEL_SYS,sys,count);
        ascolto_live_app_feed_audio(app,ASCOLTO_CHANNEL_MIC,mic,count);
    }
    CHECK(asr_calls==0&&begin_calls==0);CHECK(!ascolto_live_app_stop_session(app));CHECK(!app->files.storage_error);
}
static void claim(ascolto_deferred_store_t *store,ascolto_deferred_job_t *job) { CHECK(!ascolto_deferred_claim_next(store,job)); }
static int64_t bytes(const char *path) { struct stat info;CHECK(!stat(path,&info));return info.st_size; }
static char *read_text(const char *path) { FILE *f=fopen(path,"rb");CHECK(f);CHECK(!fseek(f,0,SEEK_END));long size=ftell(f);CHECK(size>=0);rewind(f);char *text=calloc((size_t)size+1,1);CHECK(text);CHECK(fread(text,1,(size_t)size,f)==(size_t)size);fclose(f);return text; }
static bool pcm_zero(const float *pcm,int from,int to) { for(int i=from;i<to;i++)if(pcm[i]!=0)return false;return true; }
static bool pcm_signal(const float *pcm,int from,int to) { for(int i=from;i<to;i++)if(fabsf(pcm[i])>.1f)return true;return false; }
/* One engine, one lock: while the capture side holds it a replay cannot enter
 * the model, because both use the owner's mutex and not a private copy. */
static ascolto_live_app_t *blocked_app; static ascolto_deferred_store_t *blocked_store;
static ascolto_deferred_job_t *blocked_job;
static void *run_blocked_replay(void *unused) {
    (void)unused;
    ascolto_deferred_process_job(blocked_app,blocked_store,blocked_job,stop_replay,NULL);
    return NULL;
}

static void *run_pipeline(void *context) {
    (void)context;
    char directory[]="/tmp/ascolto-deferred-pipeline-XXXXXX";CHECK(mkdtemp(directory));
    ascolto_live_app_t *capture=calloc(1,sizeof(*capture)),*replay=calloc(1,sizeof(*replay));CHECK(capture&&replay);
    pthread_mutex_init(&capture->lock,NULL);pthread_cond_init(&capture->session_cond,NULL);pthread_mutex_init(&capture->snapshot_lock,NULL);pthread_mutex_init(&capture->asr_lock,NULL);capture->asr_mutex=&capture->asr_lock;
    ascolto_config_init_defaults(&capture->config);capture->config.auto_trigger_mic=false;capture->config.save_audio=false;
    snprintf(capture->config.config_path,sizeof(capture->config.config_path),"%s/config.json",directory);snprintf(capture->config.output_dir,sizeof(capture->config.output_dir),"%s/calls",directory);
    capture->deferred_worker=(void*)1;capture->local_models=(void*)1;capture->state=ASCOLTO_STATE_IDLE;
    CHECK(!ascolto_audio_chunker_init(&capture->mic_chunks,ASCOLTO_CHANNEL_MIC));CHECK(!ascolto_audio_chunker_init(&capture->sys_chunks,ASCOLTO_CHANNEL_SYS));
    ascolto_whistle_t whistle={.loaded=true};replay->whistle=&whistle;replay->config=capture->config;replay->local_models=(void*)1;reset_engine(replay);
    /* ascolto_deferred_start gives the replay context the owner's engine lock. */
    replay->asr_mutex=&capture->asr_lock;
    ascolto_deferred_store_t *store=NULL;CHECK(!ascolto_deferred_store_open(capture->config.config_path,&store));CHECK(!ascolto_deferred_worker_start(store));
    capture_fixture(capture);ascolto_deferred_job_t job={0};claim(store,&job);
    CHECK(job.sample_count==170*ASCOLTO_FRAME_SAMPLES);CHECK(!strcmp(job.model_id,"fixture-model"));CHECK(scalar(store,"SELECT count(*) FROM utterances")==0);
    int64_t source_size=bytes(job.sys_path);char *original=read_text(job.sys_path);stop_after=1;
    CHECK(ascolto_deferred_process_job(replay,store,&job,stop_replay,NULL)==1);CHECK(asr_calls==1);CHECK(scalar(store,"SELECT count(*) FROM native_transcription_segments")==1);CHECK(scalar(store,"SELECT count(*) FROM utterances")==1);CHECK(bytes(job.sys_path)==source_size);char *retained=read_text(job.sys_path);CHECK(!memcmp(original,retained,(size_t)source_size));free(retained);
    CHECK(!ascolto_deferred_defer(store,job.id));ascolto_deferred_job_clear(&job);claim(store,&job);stop_after=0;
    CHECK(!ascolto_deferred_process_job(replay,store,&job,stop_replay,NULL));CHECK(asr_calls==2);CHECK(scalar(store,"SELECT count(*) FROM utterances")==2);
    char *before=read_text(replay->files.md_path);CHECK(strstr(before,"Synthetic remote statement 1."));CHECK(strstr(before,"Synthetic remote statement 2."));
    /* Explicit retry after a publication/final-state failure must reproduce the
     * same exports from immutable utterance IDs without another model call. */
    CHECK(!ascolto_deferred_finish(store,job.id,"failed","fixture_publication_failure"));CHECK(!ascolto_deferred_retry(store,job.id));ascolto_deferred_job_clear(&job);claim(store,&job);
    CHECK(!ascolto_deferred_process_job(replay,store,&job,stop_replay,NULL));CHECK(asr_calls==2);char *after=read_text(replay->files.md_path);CHECK(!strcmp(before,after));free(before);free(after);
    CHECK(bytes(job.mic_path)==source_size);retained=read_text(job.sys_path);CHECK(!memcmp(original,retained,(size_t)source_size));free(original);free(retained);CHECK(!ascolto_deferred_finish(store,job.id,"completed",NULL));
    ascolto_deferred_finalize_job(replay,&job);CHECK(access(job.mic_path,F_OK)!=0&&access(job.sys_path,F_OK)!=0);ascolto_deferred_job_clear(&job);

    asr_calls=0;fail_call=2;capture->config.save_audio=true;capture_fixture(capture);claim(store,&job);
    CHECK(ascolto_deferred_process_job(replay,store,&job,stop_replay,NULL)==-1);CHECK(asr_calls==2);CHECK(bytes(job.sys_path)==source_size);
    CHECK(!ascolto_deferred_finish(store,job.id,"failed","fixture_asr_failure"));CHECK(!ascolto_deferred_retry(store,job.id));ascolto_deferred_job_clear(&job);claim(store,&job);fail_call=0;
    CHECK(!ascolto_deferred_process_job(replay,store,&job,stop_replay,NULL));CHECK(asr_calls==3);CHECK(scalar(store,"SELECT count(*) FROM utterances")==4);
    CHECK(!ascolto_deferred_finish(store,job.id,"completed",NULL));
    /* Compression committed a valid archive before a crash interrupted removal
     * of its two raw sources. Retry must trust the ready archive, retain its
     * exact bytes and remove the single remaining raw without recompression. */
    FILE *archive=fopen(replay->files.m4a_path,"wb");CHECK(archive);const char payload[]="Synthetic ready archive";CHECK(fwrite(payload,1,sizeof(payload),archive)==sizeof(payload));CHECK(!fclose(archive));
    ascolto_db_artifact_t artifact={.session_id=job.session_id,.kind="audio_m4a",.path=replay->files.m4a_path,.state="ready"};CHECK(!ascolto_db_artifact_put(ascolto_deferred_store_database(store),&artifact));
    CHECK(!unlink(job.mic_path));CHECK(access(job.sys_path,F_OK)==0);
    ascolto_deferred_finalize_job(replay,&job);CHECK(archive_calls==0);CHECK(access(job.sys_path,F_OK)!=0);char *saved_archive=read_text(replay->files.m4a_path);CHECK(!memcmp(saved_archive,payload,sizeof(payload)));free(saved_archive);
    ascolto_deferred_job_clear(&job);
    /* The same recovery for a call that keeps its two channel files: both
     * ready rows and both readable files make the archive authoritative. */
    asr_calls=0;capture_fixture(capture);claim(store,&job);
    CHECK(!ascolto_deferred_process_job(replay,store,&job,stop_replay,NULL));CHECK(!ascolto_deferred_finish(store,job.id,"completed",NULL));
    {
        char folder[1024],mic[1100],sys[1100];snprintf(folder,sizeof(folder),"%s",replay->files.m4a_path);*strrchr(folder,'/')=0;
        ascolto_archive_channel_paths(folder,mic,sys,sizeof(mic));
        const char *paths[2]={mic,sys},*kinds[2]={"audio_mic_flac","audio_sys_flac"};
        for(int ch=0;ch<2;ch++){
            FILE *side=fopen(paths[ch],"wb");CHECK(side);CHECK(fwrite(payload,1,sizeof(payload),side)==sizeof(payload));CHECK(!fclose(side));
            ascolto_db_artifact_t channel={.session_id=job.session_id,.kind=kinds[ch],.path=paths[ch],.state="ready"};CHECK(!ascolto_db_artifact_put(ascolto_deferred_store_database(store),&channel));
        }
        CHECK(!unlink(job.mic_path));CHECK(access(job.sys_path,F_OK)==0);
        ascolto_deferred_finalize_job(replay,&job);CHECK(archive_calls==0);CHECK(access(job.sys_path,F_OK)!=0);
        for(int ch=0;ch<2;ch++){char *kept=read_text(paths[ch]);CHECK(!memcmp(kept,payload,sizeof(payload)));free(kept);}
    }
    ascolto_deferred_job_clear(&job);capture->config.save_audio=false;

    /* Changing a committed segment before retry invalidates its source digest. */
    asr_calls=0;capture_fixture(capture);claim(store,&job);stop_after=1;CHECK(ascolto_deferred_process_job(replay,store,&job,stop_replay,NULL)==1);stop_after=0;
    FILE *source=fopen(job.sys_path,"r+b");CHECK(source);CHECK(!fseek(source,1000*(long)sizeof(float),SEEK_SET));float changed=.5f;CHECK(fwrite(&changed,sizeof(changed),1,source)==1);fclose(source);
    CHECK(ascolto_deferred_process_job(replay,store,&job,stop_replay,NULL)==-1);CHECK(asr_calls==1);CHECK(bytes(job.sys_path)==source_size);CHECK(!ascolto_deferred_finish(store,job.id,"failed","fixture_source_changed"));ascolto_deferred_job_clear(&job);

    /* A source changing while a job is replayed also fails before completion. */
    asr_calls=0;capture_fixture(capture);claim(store,&job);mutate_path=job.sys_path;mutated=0;
    CHECK(ascolto_deferred_process_job(replay,store,&job,stop_replay,NULL)==-1);CHECK(mutated);CHECK(!ascolto_deferred_finish(store,job.id,"failed","fixture_source_changed"));mutate_path=NULL;ascolto_deferred_job_clear(&job);
    /* The application must neither mask a quiet concurrent MIC nor discard
     * model greetings/repetitions after successful recognition. */
    asr_calls=0;authority_fixture=true;capture_fixture(capture);claim(store,&job);
    expected_count=(int)job.sample_count;
    expected_pcm[ASCOLTO_CHANNEL_MIC]=(float*)read_text(job.mic_path);
    expected_pcm[ASCOLTO_CHANNEL_SYS]=(float*)read_text(job.sys_path);
    /* Simulate an in-flight version 2 job on upgrade: its already-committed SYS
     * checkpoint is unchanged, and the remaining MIC must still use raw PCM. */
    stop_after=1;
    CHECK(ascolto_deferred_process_job(replay,store,&job,stop_replay,NULL)==1);CHECK(asr_calls==1);
    sqlite3_stmt *legacy=NULL;
    CHECK(!sqlite3_prepare_v2(ascolto_db_sqlite(ascolto_deferred_store_database(store)),
        "UPDATE native_transcription_segments SET checkpoint_version=2 WHERE job_id=?1",-1,&legacy,NULL));
    sqlite3_bind_int64(legacy,1,job.id);CHECK(sqlite3_step(legacy)==SQLITE_DONE);sqlite3_finalize(legacy);
    CHECK(!ascolto_deferred_defer(store,job.id));ascolto_deferred_job_clear(&job);claim(store,&job);stop_after=0;
    CHECK(!ascolto_deferred_process_job(replay,store,&job,stop_replay,NULL));CHECK(asr_calls==2);
    CHECK(scalar(store,"SELECT count(*) FROM utterances WHERE text='Buongiorno.'")==1);
    CHECK(scalar(store,"SELECT count(*) FROM utterances WHERE text='Sì, sì, sì, sì, sì, poi tieni premuto L.'")==1);
    CHECK(scalar(store,"SELECT count(*) FROM native_transcription_segments WHERE checkpoint_version=2")>0);
    /* An old filtered checkpoint must never masquerade as complete-audio ASR. */
    sqlite3_stmt *old_checkpoint=NULL;
    CHECK(!sqlite3_prepare_v2(ascolto_db_sqlite(ascolto_deferred_store_database(store)),
        "UPDATE native_transcription_segments SET checkpoint_version=1 WHERE job_id=?1",-1,&old_checkpoint,NULL));
    sqlite3_bind_int64(old_checkpoint,1,job.id);CHECK(sqlite3_step(old_checkpoint)==SQLITE_DONE);sqlite3_finalize(old_checkpoint);
    CHECK(ascolto_deferred_process_job(replay,store,&job,stop_replay,NULL)==-1);CHECK(asr_calls==2);
    CHECK(scalar(store,"SELECT count(*) FROM utterances WHERE text='Buongiorno.'")==1);
    CHECK(bytes(job.mic_path)==source_size&&bytes(job.sys_path)==source_size);
    CHECK(!ascolto_deferred_finish(store,job.id,"failed","fixture_old_checkpoint"));ascolto_deferred_job_clear(&job);
    free(expected_pcm[0]);free(expected_pcm[1]);authority_fixture=false;
    /* Cancellation at a full window must resume in SYS/MIC order, including
     * cached empty results and the final 13 samples, without another inference. */
    asr_calls=0;complete_fixture=true;fixture_samples=60*ASCOLTO_SAMPLE_RATE+13;
    capture_fixture(capture);claim(store,&job);expected_count=(int)job.sample_count;
    expected_pcm[0]=(float*)read_text(job.mic_path);expected_pcm[1]=(float*)read_text(job.sys_path);
    int previous_turns=scalar(store,"SELECT count(*) FROM utterances");
    int previous_segments=scalar(store,"SELECT count(*) FROM native_transcription_segments");
    stop_after=1;CHECK(ascolto_deferred_process_job(replay,store,&job,stop_replay,NULL)==1);CHECK(asr_calls==1);
    CHECK(scalar(store,"SELECT count(*) FROM native_transcription_segments")==previous_segments+1);
    CHECK(!ascolto_deferred_defer(store,job.id));ascolto_deferred_job_clear(&job);claim(store,&job);stop_after=0;
    CHECK(!ascolto_deferred_process_job(replay,store,&job,stop_replay,NULL));CHECK(asr_calls==6);
    CHECK(scalar(store,"SELECT count(*) FROM native_transcription_segments")==previous_segments+6);
    CHECK(scalar(store,"SELECT count(*) FROM utterances")==previous_turns);
    CHECK(!ascolto_deferred_process_job(replay,store,&job,stop_replay,NULL));CHECK(asr_calls==6);
    const char *benchmark=getenv("ASCOLTO_REPLAY_BENCHMARK");
    if(benchmark) {
        clock_t start=clock();
        for(int i=0;i<atoi(benchmark);i++)CHECK(!ascolto_deferred_process_job(replay,store,&job,stop_replay,NULL));
        printf("Cached replay CPU: %.6f seconds (%s repetitions, 60 seconds + 13 samples)\n",(double)(clock()-start)/CLOCKS_PER_SEC,benchmark);
    }
    CHECK(!ascolto_deferred_finish(store,job.id,"completed",NULL));ascolto_deferred_job_clear(&job);
    free(expected_pcm[0]);free(expected_pcm[1]);complete_fixture=false;
    /* The actual deferred consumer cancels echo, retains a quiet overlapping
     * reply and model repetitions, preserves SYS/raw files and resumes after a
     * committed SYS request without resetting AEC at the MIC boundary. */
    asr_calls=0;echo_fixture=true;fixture_samples=60*ASCOLTO_SAMPLE_RATE+13;
    capture_fixture(capture);claim(store,&job);expected_count=(int)job.sample_count;
    expected_pcm[0]=(float*)read_text(job.mic_path);expected_pcm[1]=(float*)read_text(job.sys_path);
    stop_after=1;CHECK(ascolto_deferred_process_job(replay,store,&job,stop_replay,NULL)==1);CHECK(asr_calls==1);
    CHECK(!ascolto_deferred_defer(store,job.id));ascolto_deferred_job_clear(&job);claim(store,&job);stop_after=0;
    CHECK(!ascolto_deferred_process_job(replay,store,&job,stop_replay,NULL));CHECK(asr_calls==6);
    CHECK(scalar(store,"SELECT count(*) FROM utterances WHERE text='Hello. Yes, yes, yes. Quiet local reply.' AND json_extract(metadata_json,'$.echo_cancellation')='speexdsp-1.2.1'")==3);
    CHECK(!ascolto_deferred_process_job(replay,store,&job,stop_replay,NULL));CHECK(asr_calls==6);
    char *raw_mic=read_text(job.mic_path),*raw_sys=read_text(job.sys_path);
    CHECK(!memcmp(raw_mic,expected_pcm[0],(size_t)expected_count*sizeof(float)));
    CHECK(!memcmp(raw_sys,expected_pcm[1],(size_t)expected_count*sizeof(float)));
    free(raw_mic);free(raw_sys);
    /* Even a change below the processor's PCM16 precision invalidates the
     * original-source hash, rather than reusing an unchanged cleaned digest. */
    FILE *changed_mic=fopen(job.mic_path,"r+b");CHECK(changed_mic);float tiny=1e-10f;
    CHECK(fwrite(&tiny,sizeof(tiny),1,changed_mic)==1);CHECK(!fclose(changed_mic));
    CHECK(ascolto_deferred_process_job(replay,store,&job,stop_replay,NULL)==-1);CHECK(asr_calls==6);
    CHECK(!ascolto_deferred_finish(store,job.id,"failed","fixture_source_changed"));ascolto_deferred_job_clear(&job);
    free(expected_pcm[0]);free(expected_pcm[1]);echo_fixture=false;

    /* Ticket 23: a paused capture keeps the timeline as silence. The raw files
     * (future replay input), the chunker and native AEC all see zeros, so no
     * model text can come from the paused interval. */
    asr_calls=0;pause_fixture=true;fixture_samples=4*ASCOLTO_SAMPLE_RATE;
    capture_fixture(capture);claim(store,&job);
    CHECK(job.sample_count==fixture_samples);
    CHECK(bytes(job.mic_path)==(int64_t)fixture_samples*(int64_t)sizeof(float));
    float *paused_mic=(float*)read_text(job.mic_path),*paused_sys=(float*)read_text(job.sys_path);
    CHECK(pcm_signal(paused_sys,0,ASCOLTO_SAMPLE_RATE));
    CHECK(pcm_zero(paused_sys,ASCOLTO_SAMPLE_RATE,3*ASCOLTO_SAMPLE_RATE));
    CHECK(pcm_signal(paused_sys,3*ASCOLTO_SAMPLE_RATE,4*ASCOLTO_SAMPLE_RATE));
    CHECK(pcm_zero(paused_mic,ASCOLTO_SAMPLE_RATE,3*ASCOLTO_SAMPLE_RATE));
    free(paused_mic);free(paused_sys);
    CHECK(!ascolto_deferred_process_job(replay,store,&job,stop_replay,NULL));
    CHECK(asr_calls==2);
    CHECK(scalar_id(store,"SELECT count(*) FROM utterances WHERE session_id=?1",job.session_id)==0);
    CHECK(scalar_id(store,"SELECT count(*) FROM native_transcription_segments WHERE job_id=?1",job.id)==2);
    CHECK(!ascolto_deferred_finish(store,job.id,"completed",NULL));
    ascolto_deferred_job_clear(&job);pause_fixture=false;
    /* An upgraded installation can still finish a job queued by an older build:
       its metadata must not bring the retired cloud switches back. */
    archive_calls=0;asr_calls=0;fixture_samples=170*ASCOLTO_FRAME_SAMPLES;capture_fixture(capture);
    sqlite3 *jobs=ascolto_db_sqlite(ascolto_deferred_store_database(store));
    CHECK(!sqlite3_exec(jobs,"UPDATE native_transcription_jobs SET metadata_json=json_patch(metadata_json,"
        "'{\"retain_audio\":true,\"cloud_recap\":true,\"recap_tts\":true}') WHERE state='queued'",NULL,NULL,NULL));
    claim(store,&job);
    CHECK(!ascolto_deferred_process_job(replay,store,&job,stop_replay,NULL));
    CHECK(replay->files.retain_audio);
    CHECK(!replay->config.cloud_recap&&!replay->config.recap_tts);
    CHECK(!ascolto_deferred_finish(store,job.id,"completed",NULL));
    ascolto_deferred_finalize_job(replay,&job);
    CHECK(archive_calls==1);                 /* Local archiving still runs once. */
    CHECK(!replay->config.cloud_recap);      /* No legacy upload or TTS was launched. */
    ascolto_deferred_job_clear(&job);
    asr_calls=0;fixture_samples=170*ASCOLTO_FRAME_SAMPLES;capture_fixture(capture);claim(store,&job);
    blocked_app=replay;blocked_store=store;blocked_job=&job;pthread_mutex_lock(&capture->asr_lock);
    pthread_t blocked_replay;CHECK(!pthread_create(&blocked_replay,NULL,run_blocked_replay,NULL));
    usleep(200000);
    CHECK(asr_calls==0);   /* The held engine lock keeps the replay out. */
    pthread_mutex_unlock(&capture->asr_lock);
    pthread_join(blocked_replay,NULL);CHECK(asr_calls>=1);
    printf("Shared engine lock: %d checks passed so far\n",checks);
    ascolto_deferred_job_clear(&job);
    ascolto_deferred_store_close(store);ascolto_audio_chunker_free(&capture->mic_chunks);ascolto_audio_chunker_free(&capture->sys_chunks);ascolto_audio_chunker_free(&replay->mic_chunks);ascolto_audio_chunker_free(&replay->sys_chunks);pthread_mutex_destroy(&capture->snapshot_lock);pthread_cond_destroy(&capture->session_cond);pthread_mutex_destroy(&capture->lock);free(capture);free(replay);
    printf("Deferred pipeline: %d checks passed\n",checks);return NULL;
}

int main(void) {
    pthread_attr_t attributes;
    pthread_t worker;
    CHECK(!pthread_attr_init(&attributes));
    CHECK(!pthread_attr_setstacksize(&attributes,512*1024));
    /* No CHECK after launch: the worker owns the shared counter until it joins. */
    if(pthread_create(&worker,&attributes,run_pipeline,NULL))abort();
    int joined=pthread_join(worker,NULL);
    pthread_attr_destroy(&attributes);
    return joined?1:0;
}
