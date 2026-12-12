#include "rime_shim.h"

#include <dlfcn.h>
#ifdef __APPLE__
#include <limits.h>
#include <unistd.h>
#endif
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// Official librime v1.0+ stable C ABI declarations (matching rime/librime src/rime_api.h).
typedef int RimeBool;
typedef uintptr_t RimeSessionId;
typedef void (*RimeNotificationHandler)(
    void* context_object,
    RimeSessionId session_id,
    const char* message_type,
    const char* message_value
);

#define TF_RIME_STRUCT_INIT(Type, var) \
    do { \
        memset(&(var), 0, sizeof(Type)); \
        (var).data_size = (int)(sizeof(Type) - sizeof((var).data_size)); \
    } while (0)

typedef struct rime_traits_t {
    int data_size;
    const char* shared_data_dir;
    const char* user_data_dir;
    const char* distribution_name;
    const char* distribution_code_name;
    const char* distribution_version;
    const char* app_name;
    const char** modules;
    int min_log_level;
    const char* log_dir;
    const char* prebuilt_data_dir;
    const char* staging_dir;
} RimeTraits;

typedef struct {
    int length;
    int cursor_pos;
    int sel_start;
    int sel_end;
    char* preedit;
} RimeComposition;

typedef struct rime_candidate_t {
    char* text;
    char* comment;
    void* reserved;
} RimeCandidate;

typedef struct {
    int page_size;
    int page_no;
    RimeBool is_last_page;
    int highlighted_candidate_index;
    int num_candidates;
    RimeCandidate* candidates;
    char* select_keys;
} RimeMenu;

typedef struct rime_commit_t {
    int data_size;
    char* text;
} RimeCommit;

typedef struct rime_context_t {
    int data_size;
    RimeComposition composition;
    RimeMenu menu;
    char* commit_text_preview;
    char** select_labels;
} RimeContext;

typedef struct rime_status_t {
    int data_size;
    char* schema_id;
    char* schema_name;
    RimeBool is_disabled;
    RimeBool is_composing;
    RimeBool is_ascii_mode;
    RimeBool is_full_shape;
    RimeBool is_simplified;
    RimeBool is_traditional;
    RimeBool is_ascii_punct;
} RimeStatus;

typedef struct RimeSchemaList RimeSchemaList;
typedef struct RimeConfig RimeConfig;
typedef struct RimeConfigIterator RimeConfigIterator;
typedef struct RimeModule RimeModule;

typedef struct rime_api_t {
    int data_size;

    /* setup */
    void (*setup)(RimeTraits* traits);
    void (*set_notification_handler)(RimeNotificationHandler handler, void* context_object);

    /* entry and exit */
    void (*initialize)(RimeTraits* traits);
    void (*finalize)(void);

    RimeBool (*start_maintenance)(RimeBool full_check);
    RimeBool (*is_maintenance_mode)(void);
    void (*join_maintenance_thread)(void);

    /* deployment */
    void (*deployer_initialize)(RimeTraits* traits);
    RimeBool (*prebuild)(void);
    RimeBool (*deploy)(void);
    RimeBool (*deploy_schema)(const char* schema_file);
    RimeBool (*deploy_config_file)(const char* file_name, const char* version_key);
    RimeBool (*sync_user_data)(void);

    /* session management */
    RimeSessionId (*create_session)(void);
    RimeBool (*find_session)(RimeSessionId session_id);
    RimeBool (*destroy_session)(RimeSessionId session_id);
    void (*cleanup_stale_sessions)(void);
    void (*cleanup_all_sessions)(void);

    /* input */
    RimeBool (*process_key)(RimeSessionId session_id, int keycode, int mask);
    RimeBool (*commit_composition)(RimeSessionId session_id);
    void (*clear_composition)(RimeSessionId session_id);

    /* output */
    RimeBool (*get_commit)(RimeSessionId session_id, RimeCommit* commit);
    RimeBool (*free_commit)(RimeCommit* commit);
    RimeBool (*get_context)(RimeSessionId session_id, RimeContext* context);
    RimeBool (*free_context)(RimeContext* context);
    RimeBool (*get_status)(RimeSessionId session_id, RimeStatus* status);
    RimeBool (*free_status)(RimeStatus* status);

    /* runtime options */
    void (*set_option)(RimeSessionId session_id, const char* option, RimeBool value);
    RimeBool (*get_option)(RimeSessionId session_id, const char* option);
    void (*set_property)(RimeSessionId session_id, const char* prop, const char* value);
    RimeBool (*get_property)(RimeSessionId session_id, const char* prop, char* value, size_t buffer_size);

    /* API table slots through get_input, in librime ABI order. */
    RimeBool (*get_schema_list)(RimeSchemaList* list);
    void (*free_schema_list)(RimeSchemaList* list);
    RimeBool (*get_current_schema)(RimeSessionId session_id, char* schema_id, size_t buffer_size);
    RimeBool (*select_schema)(RimeSessionId session_id, const char* schema_id);
    RimeBool (*schema_open)(const char* schema_id, RimeConfig* config);
    RimeBool (*config_open)(const char* config_id, RimeConfig* config);
    RimeBool (*config_close)(RimeConfig* config);
    RimeBool (*config_get_bool)(RimeConfig* config, const char* key, RimeBool* value);
    RimeBool (*config_get_int)(RimeConfig* config, const char* key, int* value);
    RimeBool (*config_get_double)(RimeConfig* config, const char* key, double* value);
    RimeBool (*config_get_string)(RimeConfig* config, const char* key, char* value, size_t buffer_size);
    const char* (*config_get_cstring)(RimeConfig* config, const char* key);
    RimeBool (*config_update_signature)(RimeConfig* config, const char* signer);
    RimeBool (*config_begin_map)(RimeConfigIterator* iterator, RimeConfig* config, const char* key);
    RimeBool (*config_next)(RimeConfigIterator* iterator);
    void (*config_end)(RimeConfigIterator* iterator);
    RimeBool (*simulate_key_sequence)(RimeSessionId session_id, const char* key_sequence);
    RimeBool (*register_module)(RimeModule* module);
    RimeModule* (*find_module)(const char* module_name);
    RimeBool (*run_task)(const char* task_name);
    const char* (*get_shared_data_dir)(void);
    const char* (*get_user_data_dir)(void);
    const char* (*get_sync_dir)(void);
    const char* (*get_user_id)(void);
    void (*get_user_data_sync_dir)(char* dir, size_t buffer_size);
    RimeBool (*config_init)(RimeConfig* config);
    RimeBool (*config_load_string)(RimeConfig* config, const char* yaml);
    RimeBool (*config_set_bool)(RimeConfig* config, const char* key, RimeBool value);
    RimeBool (*config_set_int)(RimeConfig* config, const char* key, int value);
    RimeBool (*config_set_double)(RimeConfig* config, const char* key, double value);
    RimeBool (*config_set_string)(RimeConfig* config, const char* key, const char* value);
    RimeBool (*config_get_item)(RimeConfig* config, const char* key, RimeConfig* value);
    RimeBool (*config_set_item)(RimeConfig* config, const char* key, RimeConfig* value);
    RimeBool (*config_clear)(RimeConfig* config, const char* key);
    RimeBool (*config_create_list)(RimeConfig* config, const char* key);
    RimeBool (*config_create_map)(RimeConfig* config, const char* key);
    size_t (*config_list_size)(RimeConfig* config, const char* key);
    RimeBool (*config_begin_list)(RimeConfigIterator* iterator, RimeConfig* config, const char* key);
    const char* (*get_input)(RimeSessionId session_id);
} RimeApi;

typedef RimeApi* (*RimeGetApiFunc)(void);
typedef RimeBool (*RimeSelectCandidateOnCurrentPageFunc)(RimeSessionId session_id, size_t index);

static void* g_rime_handle = NULL;
static RimeApi* g_rime_api = NULL;
static RimeSelectCandidateOnCurrentPageFunc g_select_on_page = NULL;
static bool g_setup_done = false;

static char* tf_strdup(const char* src) {
    if (!src) return NULL;
    size_t len = strlen(src);
    char* copy = (char*)malloc(len + 1);
    if (copy) {
        memcpy(copy, src, len + 1);
    }
    return copy;
}

static void tf_fill_traits(
    RimeTraits* traits,
    const char* shared_data_dir,
    const char* user_data_dir,
    const char* log_dir,
    const char* app_version
) {
    TF_RIME_STRUCT_INIT(RimeTraits, *traits);
    traits->shared_data_dir = shared_data_dir;
    traits->user_data_dir = user_data_dir;
    traits->distribution_name = "TypeFlow";
    traits->distribution_code_name = "TypeFlow";
    traits->distribution_version = app_version ? app_version : "0.5.0";
    traits->app_name = "rime.typeflow";
    traits->min_log_level = 2; // ERROR only to keep logs quiet
    traits->log_dir = log_dir;
}

bool tf_rime_load(const char* dylib_path, char* err_buf, size_t err_buf_len) {
    if (g_rime_api != NULL) {
        return true;
    }
    if (!dylib_path || dylib_path[0] == '\0') {
        if (err_buf && err_buf_len > 0) {
            snprintf(err_buf, err_buf_len, "Empty dylib path");
        }
        return false;
    }

    void* handle = dlopen(dylib_path, RTLD_LAZY | RTLD_LOCAL);
    if (!handle) {
        const char* dl_err = dlerror();
        if (err_buf && err_buf_len > 0) {
            snprintf(err_buf, err_buf_len, "%s", dl_err ? dl_err : "dlopen failed");
        }
        return false;
    }

    RimeGetApiFunc get_api = (RimeGetApiFunc)dlsym(handle, "rime_get_api");
    if (!get_api) {
        dlclose(handle);
        if (err_buf && err_buf_len > 0) {
            snprintf(err_buf, err_buf_len, "Symbol rime_get_api not found");
        }
        return false;
    }

    RimeApi* api = get_api();
    if (!api || !api->initialize || !api->create_session || !api->process_key) {
        dlclose(handle);
        if (err_buf && err_buf_len > 0) {
            snprintf(err_buf, err_buf_len, "rime_get_api() returned incomplete API table");
        }
        return false;
    }

    g_rime_handle = handle;
    g_rime_api = api;
    g_select_on_page = (RimeSelectCandidateOnCurrentPageFunc)dlsym(handle, "RimeSelectCandidateOnCurrentPage");
    return true;
}

bool tf_rime_is_loaded(void) {
    return g_rime_api != NULL;
}

#ifdef __APPLE__
// Full maintenance in librime 1.18 builds independent tables concurrently.
// On macOS this can fault in Table::OnBuildFinish while mapping small tables.
// Deploy one schema at a time, with dependencies before the active schema.
static bool tf_deploy_schema(const RimeTraits* traits, const char* file) {
    const char* roots[] = { traits->user_data_dir, traits->shared_data_dir };
    char path[PATH_MAX];
    for (size_t i = 0; i < 2; ++i) {
        int n = snprintf(path, sizeof(path), "%s/%s", roots[i], file);
        if (n < 0 || (size_t)n >= sizeof(path)) return false;
        if (access(path, R_OK) == 0) return g_rime_api->deploy_schema(path) != 0;
    }
    return false;
}
#endif

static bool tf_start(const char* shared_data_dir, const char* user_data_dir,
                     const char* log_dir, const char* app_version,
                     bool use_personal, bool redeploy) {
    if (!g_rime_api) return false;
    if (redeploy && g_rime_api->finalize) g_rime_api->finalize();

    RimeTraits traits;
    tf_fill_traits(&traits, shared_data_dir, user_data_dir, log_dir, app_version);
    if (!g_setup_done && g_rime_api->setup) {
        g_rime_api->setup(&traits);
        g_setup_done = true;
    }
    g_rime_api->initialize(&traits);
#ifdef __APPLE__
    if (!g_rime_api->deployer_initialize || !g_rime_api->deploy_config_file ||
        !g_rime_api->deploy_schema) return false;
    g_rime_api->deployer_initialize(&traits);
    return g_rime_api->deploy_config_file("default.yaml", "config_version") &&
           tf_deploy_schema(&traits, "melt_eng.schema.yaml") &&
           tf_deploy_schema(&traits, "typeflow_shortcodes.schema.yaml") &&
           (!use_personal || tf_deploy_schema(&traits, "typeflow_user.schema.yaml")) &&
           tf_deploy_schema(&traits, "typeflow_pinyin.schema.yaml");
#else
    (void)use_personal;
    if (g_rime_api->start_maintenance && g_rime_api->start_maintenance(redeploy) &&
        g_rime_api->join_maintenance_thread) {
        g_rime_api->join_maintenance_thread();
    }
    return true;
#endif
}

bool tf_rime_initialize(const char* shared_data_dir, const char* user_data_dir,
                        const char* log_dir, const char* app_version, bool use_personal) {
    return tf_start(shared_data_dir, user_data_dir, log_dir, app_version, use_personal, false);
}

bool tf_rime_redeploy(const char* shared_data_dir, const char* user_data_dir,
                      const char* log_dir, const char* app_version, bool use_personal) {
    return tf_start(shared_data_dir, user_data_dir, log_dir, app_version, use_personal, true);
}

void tf_rime_finalize(void) {
    if (g_rime_api && g_rime_api->finalize) {
        g_rime_api->finalize();
    }
}

TFRimeSessionId tf_rime_create_session(void) {
    if (!g_rime_api || !g_rime_api->create_session) return 0;
    return g_rime_api->create_session();
}

bool tf_rime_find_session(TFRimeSessionId session_id) {
    if (!g_rime_api || !g_rime_api->find_session || session_id == 0) return false;
    return g_rime_api->find_session(session_id) != 0;
}

void tf_rime_destroy_session(TFRimeSessionId session_id) {
    if (g_rime_api && g_rime_api->destroy_session && session_id != 0) {
        g_rime_api->destroy_session(session_id);
    }
}

bool tf_rime_process_key(TFRimeSessionId session_id, int keycode, int mask) {
    if (!g_rime_api || !g_rime_api->process_key || session_id == 0) return false;
    return g_rime_api->process_key(session_id, keycode, mask) != 0;
}

bool tf_rime_commit_composition(TFRimeSessionId session_id) {
    if (!g_rime_api || !g_rime_api->commit_composition || session_id == 0) return false;
    return g_rime_api->commit_composition(session_id) != 0;
}

void tf_rime_clear_composition(TFRimeSessionId session_id) {
    if (g_rime_api && g_rime_api->clear_composition && session_id != 0) {
        g_rime_api->clear_composition(session_id);
    }
}

char* tf_rime_take_commit(TFRimeSessionId session_id) {
    if (!g_rime_api || !g_rime_api->get_commit || session_id == 0) return NULL;
    RimeCommit commit;
    TF_RIME_STRUCT_INIT(RimeCommit, commit);
    if (!g_rime_api->get_commit(session_id, &commit)) {
        return NULL;
    }
    char* text = tf_strdup(commit.text);
    if (g_rime_api->free_commit) {
        g_rime_api->free_commit(&commit);
    }
    return text;
}

void tf_rime_free_string(char* str) {
    free(str);
}

char* tf_rime_copy_input(TFRimeSessionId session_id) {
    if (!g_rime_api || session_id == 0 || g_rime_api->data_size <= 0 ||
        (size_t)g_rime_api->data_size + sizeof(g_rime_api->data_size) <
            offsetof(RimeApi, get_input) + sizeof(g_rime_api->get_input) ||
        !g_rime_api->get_input) {
        return NULL;
    }
    return tf_strdup(g_rime_api->get_input(session_id));
}

bool tf_rime_get_state(TFRimeSessionId session_id, TFRimeState* out_state) {
    if (!g_rime_api || !out_state || session_id == 0) return false;
    memset(out_state, 0, sizeof(TFRimeState));

    if (g_rime_api->get_status) {
        RimeStatus status;
        TF_RIME_STRUCT_INIT(RimeStatus, status);
        if (g_rime_api->get_status(session_id, &status)) {
            out_state->is_composing = status.is_composing != 0;
            out_state->is_ascii_mode = status.is_ascii_mode != 0;
            out_state->is_ascii_punct = status.is_ascii_punct != 0;
            out_state->is_full_shape = status.is_full_shape != 0;
            out_state->schema_id = tf_strdup(status.schema_id);
            out_state->schema_name = tf_strdup(status.schema_name);
            if (g_rime_api->free_status) {
                g_rime_api->free_status(&status);
            }
        }
    }

    if (g_rime_api->get_context) {
        RimeContext ctx;
        TF_RIME_STRUCT_INIT(RimeContext, ctx);
        if (g_rime_api->get_context(session_id, &ctx)) {
            out_state->preedit = tf_strdup(ctx.composition.preedit);
            out_state->cursor_pos = ctx.composition.cursor_pos;
            out_state->sel_start = ctx.composition.sel_start;
            out_state->sel_end = ctx.composition.sel_end;
            out_state->page_size = ctx.menu.page_size;
            out_state->page_no = ctx.menu.page_no;
            out_state->is_last_page = ctx.menu.is_last_page != 0;
            out_state->highlighted_index = ctx.menu.highlighted_candidate_index;
            out_state->commit_text_preview = tf_strdup(ctx.commit_text_preview);

            int count = ctx.menu.num_candidates;
            if (count > 0 && ctx.menu.candidates != NULL) {
                out_state->candidates = (TFRimeCandidate*)calloc((size_t)count, sizeof(TFRimeCandidate));
                if (out_state->candidates) {
                    out_state->num_candidates = count;
                    for (int i = 0; i < count; i++) {
                        out_state->candidates[i].text = tf_strdup(ctx.menu.candidates[i].text);
                        out_state->candidates[i].comment = tf_strdup(ctx.menu.candidates[i].comment);
                    }
                }
            }

            if (g_rime_api->free_context) {
                g_rime_api->free_context(&ctx);
            }
        }
    }

    return true;
}

void tf_rime_free_state(TFRimeState* state) {
    if (!state) return;
    free(state->preedit);
    free(state->commit_text_preview);
    free(state->schema_id);
    free(state->schema_name);
    if (state->candidates) {
        for (int i = 0; i < state->num_candidates; i++) {
            free(state->candidates[i].text);
            free(state->candidates[i].comment);
        }
        free(state->candidates);
    }
    memset(state, 0, sizeof(TFRimeState));
}

void tf_rime_set_option(TFRimeSessionId session_id, const char* option, bool value) {
    if (g_rime_api && g_rime_api->set_option && session_id != 0 && option) {
        g_rime_api->set_option(session_id, option, value ? 1 : 0);
    }
}

bool tf_rime_get_option(TFRimeSessionId session_id, const char* option) {
    if (!g_rime_api || !g_rime_api->get_option || session_id == 0 || !option) return false;
    return g_rime_api->get_option(session_id, option) != 0;
}

bool tf_rime_select_candidate_on_page(TFRimeSessionId session_id, int index) {
    if (session_id == 0 || index < 0) return false;
    if (g_select_on_page) {
        return g_select_on_page(session_id, (size_t)index) != 0;
    }
    // Fallback: send digit key '1'..'9'
    if (index < 9) {
        return tf_rime_process_key(session_id, '1' + index, 0);
    }
    return false;
}
