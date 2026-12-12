#include "rime_shim.h"
#include <stdio.h>
#include <string.h>

// Exercise the production shim without a TypeFlow host or a network client.
int main(int argc, char **argv) {
    bool redeploy = argc == 5 && strcmp(argv[4], "--redeploy") == 0;
    if (argc != 4 && !redeploy) return 2;
    char error[256] = {0};
    if (!tf_rime_load(argv[1], error, sizeof(error))) {
        fprintf(stderr, "%s\n", error);
        return 1;
    }
    if (!tf_rime_initialize(argv[2], argv[3], argv[3], "test", true)) return 1;
    TFRimeSessionId session = tf_rime_create_session();
    if (!session) return 1;
    char code[16], expected[32];
    unsigned count = 0;
    while (scanf("%15s %31s", code, expected) == 2) {
        for (int i = 0; code[i]; ++i) tf_rime_process_key(session, code[i], 0);
        char *raw = tf_rime_copy_input(session);
        if (!raw || strcmp(raw, code) != 0) {
            fprintf(stderr, "raw input mismatch for %s\n", code);
            return 1;
        }
        tf_rime_free_string(raw);
        tf_rime_process_key(session, strcmp(code, "localhost") == 0 ? 0xff0d : ' ', 0);
        char *actual = tf_rime_take_commit(session);
        if (!actual || strcmp(actual, expected) != 0) {
            fprintf(stderr, "%s expected %s, got %s\n", code, expected, actual ? actual : "(none)");
            return 1;
        }
        tf_rime_free_string(actual);
        ++count;
        if (redeploy && count == 3) {
            tf_rime_destroy_session(session);
            if (!tf_rime_redeploy(argv[2], argv[3], argv[3], "test", true)) return 1;
            session = tf_rime_create_session();
            if (!session) return 1;
        }
    }
    tf_rime_destroy_session(session);
    tf_rime_finalize();
    printf("Verified %u offline commits\n", count);
    return count >= 2600 ? 0 : 1;
}
