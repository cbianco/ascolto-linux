#include "ascolto/translation.h"

#include <stdio.h>
#include <string.h>
#include <unistd.h>

static int failures;

static void check(int condition, const char *message) {
    printf("[%s] %s\n", condition ? "PASS" : "FAIL", message);
    if (!condition) failures++;
}

int main(int argc, char **argv) {
    char helper[1024];
    if (argc > 1) {
        snprintf(helper, sizeof(helper), "%s", argv[1]);
    } else if (ascolto_translation_default_helper(helper, sizeof(helper)) != 0) {
        fprintf(stderr, "translation helper not found; pass its path\n");
        return 77;
    }
    if (access(helper, X_OK) != 0) {
        fprintf(stderr, "translation helper is not executable: %s\n", helper);
        return 77;
    }

    printf("helper: %s\n", helper);
    ascolto_translation_t *translation = ascolto_translation_create(helper);
    check(translation != NULL, "transport allocation");
    if (!translation) return 1;

    char status[64] = {0};
    int rc = ascolto_translation_status(translation, "en", "it", status, sizeof(status));
    printf("status en->it: rc=%d value=%s\n", rc, status);
    if (rc == ASCOLTO_TRANSLATION_OK && strcmp(status, "supported") == 0) {
        char text[64] = {0}, error[64] = {0};
        rc = ascolto_translation_translate(translation, "Hello", "en", "it",
                                           text, sizeof(text), error, sizeof(error));
        check(rc == ASCOLTO_TRANSLATION_NOT_INSTALLED && !text[0],
              "an uninstalled supported pair reports a missing pack");
        puts("SKIP installed-pack translation: English to Italian is not installed");
        ascolto_translation_destroy(translation);
        return failures ? 1 : 77;
    }
    if (rc == ASCOLTO_TRANSLATION_OK && strcmp(status, "unsupported") == 0) {
        puts("SKIP installed-pack translation: English to Italian is unsupported");
        ascolto_translation_destroy(translation);
        return 77;
    }
    check(rc == ASCOLTO_TRANSLATION_OK, "status request");
    check(strcmp(status, "installed") == 0, "English to Italian is installed");

    char output[4096] = {0};
    char error[256] = {0};
    rc = ascolto_translation_translate(translation,
                                       "Can everyone hear me okay?",
                                       "en", "it", output, sizeof(output),
                                       error, sizeof(error));
    printf("translate: rc=%d text=%s error=%s\n", rc, output, error);
    check(rc == ASCOLTO_TRANSLATION_OK, "translation request");
    check(output[0] != '\0' && strcmp(output, "Can everyone hear me okay?") != 0,
          "translation returns target-language text");

    memset(output, 0, sizeof(output));
    memset(error, 0, sizeof(error));
    rc = ascolto_translation_translate(translation,
                                       "He said \"hello\" to the team.",
                                       "en", "it", output, sizeof(output),
                                       error, sizeof(error));
    printf("quoted: rc=%d text=%s error=%s\n", rc, output, error);
    check(rc == ASCOLTO_TRANSLATION_OK && output[0] != '\0',
          "JSON quoting round-trips");

    memset(output, 0, sizeof(output));
    rc = ascolto_translation_translate(translation, "Ciao", "it", "it",
                                       output, sizeof(output), error, sizeof(error));
    check(rc == ASCOLTO_TRANSLATION_UNSUPPORTED, "same-language request is rejected");

    ascolto_translation_destroy(translation);
    printf("Translation helper result: %d failed\n", failures);
    return failures ? 1 : 0;
}
