#define _POSIX_C_SOURCE 200809L
#include "ascolto/local_stt.h"
#include "ascolto/offline.h"
#include "ascolto/storage.h"
#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <pthread.h>
/* Opt-in offline adapter verification. The caller supplies installed, pinned weights
 * in a temporary config directory and a synthetic/public speech WAV. No download. */
/* Append every non-space character so word text can be compared with the transcript. */
static void compact(const char *text, char *out, size_t cap) {
    size_t n = 0;
    for (; *text && n + 1 < cap; ++text) if (!isspace((unsigned char)*text)) out[n++] = *text;
    out[n] = 0;
}
static int run_words_test(ascolto_local_models_t *models, const ascolto_audio_buffer_t *audio) {
    const int cap = 4096;
    ascolto_stt_word_t *words = calloc((size_t)cap, sizeof(*words));
    char *joined = calloc(1, sizeof(((ascolto_stt_text_t *)0)->text) + 1);
    if (!words || !joined) { free(words); free(joined); return 2; }
    int result = 0;
    ascolto_local_stt_t session = {0};
    if (ascolto_local_models_select(models, "whisper-turbo-q5") || ascolto_local_stt_begin(models, &session)) {
        free(words); free(joined); return 1;
    }
    if (!ascolto_local_stt_has_words(&session)) { fprintf(stderr, "whisper-turbo-q5 reports no words API\n"); result = 1; }
    ascolto_stt_text_t text; int count = -1;
    struct timespec start, end; clock_gettime(CLOCK_MONOTONIC, &start);
    if (ascolto_local_stt_transcribe_words(models, &session, audio->samples, audio->num_samples, "en", NULL,
            &text, words, cap, &count)) result = 1;
    clock_gettime(CLOCK_MONOTONIC, &end);
    double elapsed = (end.tv_sec - start.tv_sec) + (end.tv_nsec - start.tv_nsec) / 1e9;
    const double duration = audio->num_samples / 16000.0;
    if (!result && count <= 0) { fprintf(stderr, "word count is %d\n", count); result = 1; }
    else if (!result) {
        for (int i = 0; i < count; ++i) {
            if (words[i].start_s > words[i].end_s || words[i].start_s < 0 || words[i].end_s > duration + 0.5 ||
                (i && words[i].start_s < words[i - 1].start_s)) result = 1;
            printf("%7.3f %7.3f %s\n", words[i].start_s, words[i].end_s, words[i].text);
        }
        compact(text.text, joined, sizeof(((ascolto_stt_text_t *)0)->text) + 1);
        size_t matched = 0; bool same = true;
        for (int i = 0; i < count && same; ++i) {
            char word[sizeof(words[i].text) + 1]; compact(words[i].text, word, sizeof(word));
            for (const char *c = word; *c; ++c) if (!joined[matched] || joined[matched++] != *c) { same = false; break; }
        }
        if (!same || joined[matched]) { fprintf(stderr, "word text does not match the transcript\n"); result = 1; }
        printf("Word timings: %s (%d words; %.3f s for %.3f s audio)\n", result ? "FAIL" : "PASS", count, elapsed, duration);
        printf("Word fixture transcript: %s\n", text.text);
    }
    ascolto_local_stt_end(models, &session);
    if (!result) {
        ascolto_local_stt_t other = {0};
        if (ascolto_local_models_select(models, "parakeet-v3-q8") || ascolto_local_stt_begin(models, &other)) result = 1;
        else {
            int none = -1; ascolto_stt_text_t ignored;
            if (ascolto_local_stt_has_words(&other)) { fprintf(stderr, "parakeet-v3-q8 reports a words API\n"); result = 1; }
            if (!ascolto_local_stt_transcribe_words(models, &other, audio->samples, audio->num_samples, "en", NULL,
                    &ignored, words, cap, &none)) { fprintf(stderr, "parakeet-v3-q8 words call succeeded\n"); result = 1; }
            printf("Adapter parakeet-v3-q8 without words API: %s\n", result ? "FAIL" : "PASS");
            ascolto_local_stt_end(models, &other);
        }
    }
    free(words); free(joined); return result;
}
static int run_test(int argc,char **argv){
    if(argc<3||argc>7){fprintf(stderr,"usage: %s TEMP_CONFIG SPEECH_WAV [MODEL_ID [LANGUAGE [EXPECTED_WORD]]] [words]\n",argv[0]);return 2;}
    bool words_mode=false;
    for(int i=3;i<argc;++i)if(!strcmp(argv[i],"words")){
        words_mode=true;
        for(int j=i;j<argc-1;++j)argv[j]=argv[j+1];
        --argc;--i;
    }
    ascolto_audio_buffer_t audio={0};if(ascolto_wav_load(argv[2],&audio)||audio.sample_rate!=16000)return 2;
    ascolto_local_models_t *models=ascolto_local_models_create(argv[1]);if(!models)return 2;
    ascolto_local_models_snapshot_t snapshot;
    for(int n=0;n<6000;n++){ascolto_local_models_snapshot(models,&snapshot);bool busy=false;for(int i=1;i<ASCOLTO_LOCAL_MODEL_COUNT;i++)if(snapshot.models[i].state==ASCOLTO_MODEL_CHECKING)busy=true;if(!busy)break;struct timespec wait={0,10000000};nanosleep(&wait,NULL);}
    const char *sequence[]={"whisper-turbo-q5","parakeet-v3-q8","qwen3-asr-1.7b","whisper-turbo-q5","parakeet-v3-q8"};
    const char *nemotron_sequence[]={"nemotron-3.5-q8","nemotron-3.5-bf16-ssd","nemotron-3.5-q8"};
    bool switching=argc>=4&&!strcmp(argv[3],"nemotron-switch");
    int result=0;
    unsigned count=switching?3:argc>=4?2:sizeof(sequence)/sizeof(sequence[0]);
    if(words_mode)count=0;
    for(unsigned i=0;i<count;i++){
        const char *model=switching?nemotron_sequence[i]:argc>=4?argv[3]:sequence[i];
        ascolto_local_stt_t session={0};
        if(ascolto_local_models_select(models,model)||ascolto_local_stt_begin(models,&session)){result=1;break;}
        ascolto_stt_text_t text;
        struct timespec start,end;clock_gettime(CLOCK_MONOTONIC,&start);
        if(ascolto_local_stt_transcribe(models,&session,audio.samples,audio.num_samples,argc>=5?argv[4]:"en",NULL,&text)||!text.text[0])result=1;
        clock_gettime(CLOCK_MONOTONIC,&end);
        if(argc==6&&!strstr(text.text,argv[5]))result=1;
        double elapsed=(end.tv_sec-start.tv_sec)+(end.tv_nsec-start.tv_nsec)/1e9;
        printf("Adapter %s: %s (%s; %.3f s for %.3f s audio)\n",model,result?"FAIL":"PASS",session.api->backend,elapsed,audio.num_samples/16000.0);
        if(argc>=4)printf("Synthetic/public fixture transcript: %s\n",text.text);fflush(stdout);
        ascolto_local_stt_end(models,&session);if(result)break;
    }
    if(!result&&words_mode)result=run_words_test(models,&audio);
    ascolto_local_models_snapshot(models,&snapshot);if(result)fprintf(stderr,"%s\n",snapshot.error);
    ascolto_local_models_destroy(models);free(audio.samples);return result;
}

/* Match the macOS audio consumer's default pthread stack. */
typedef struct { int argc; char **argv; int result; } test_args_t;
static void *run_thread(void *context) { test_args_t *args=context; args->result=run_test(args->argc,args->argv); return NULL; }
int main(int argc,char **argv) {
    test_args_t args={argc,argv,2};pthread_t thread;pthread_attr_t attributes;
    pthread_attr_init(&attributes);pthread_attr_setstacksize(&attributes,512*1024);
    int rc=pthread_create(&thread,&attributes,run_thread,&args);pthread_attr_destroy(&attributes);
    if(rc)return 2;pthread_join(thread,NULL);return args.result;
}
