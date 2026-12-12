#ifndef TYPEFLOW_RIME_SHIM_H
#define TYPEFLOW_RIME_SHIM_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef uintptr_t TFRimeSessionId;

typedef struct {
    char* text;
    char* comment;
} TFRimeCandidate;

typedef struct {
    bool is_composing;
    bool is_ascii_mode;
    bool is_ascii_punct;
    bool is_full_shape;
    char* preedit;
    int cursor_pos;
    int sel_start;
    int sel_end;
    int page_size;
    int page_no;
    bool is_last_page;
    int highlighted_index;
    int num_candidates;
    TFRimeCandidate* candidates;
    char* commit_text_preview;
    char* schema_id;
    char* schema_name;
} TFRimeState;

/// Dynamically loads librime from the given path (e.g. librime.1.dylib).
/// Returns true if loaded and rime_get_api() resolved successfully.
bool tf_rime_load(const char* dylib_path, char* err_buf, size_t err_buf_len);

/// Returns true if librime is currently loaded.
bool tf_rime_is_loaded(void);

/// Initializes librime with shared_data_dir, user_data_dir, and log_dir.
/// On macOS use_personal must match the prepared schema dependencies.
bool tf_rime_initialize(
    const char* shared_data_dir,
    const char* user_data_dir,
    const char* log_dir,
    const char* app_version,
    bool use_personal
);

/// Triggers full redeploy (e.g. after updating typeflow_user.dict.yaml).
bool tf_rime_redeploy(
    const char* shared_data_dir,
    const char* user_data_dir,
    const char* log_dir,
    const char* app_version,
    bool use_personal
);

/// Finalizes librime cleanly.
void tf_rime_finalize(void);

/// Session lifecycle.
TFRimeSessionId tf_rime_create_session(void);
bool tf_rime_find_session(TFRimeSessionId session_id);
void tf_rime_destroy_session(TFRimeSessionId session_id);

/// Feeds an X11 keysym + Rime modifier mask into the session.
bool tf_rime_process_key(TFRimeSessionId session_id, int keycode, int mask);

/// Commits or clears the current composition.
bool tf_rime_commit_composition(TFRimeSessionId session_id);
void tf_rime_clear_composition(TFRimeSessionId session_id);

/// Reads and consumes pending commit text (caller must free with tf_rime_free_string).
/// Returns NULL if no commit text is pending.
char* tf_rime_take_commit(TFRimeSessionId session_id);
/// Copies the original key buffer (caller must free with tf_rime_free_string).
char* tf_rime_copy_input(TFRimeSessionId session_id);
void tf_rime_free_string(char* str);

/// Captures current composition, candidates, and status into `out_state`.
/// Caller must release via `tf_rime_free_state(&state)`.
bool tf_rime_get_state(TFRimeSessionId session_id, TFRimeState* out_state);
void tf_rime_free_state(TFRimeState* state);

/// Gets or sets a boolean Rime session option (e.g. "ascii_mode", "ascii_punct").
void tf_rime_set_option(TFRimeSessionId session_id, const char* option, bool value);
bool tf_rime_get_option(TFRimeSessionId session_id, const char* option);

/// Selects a 0-based candidate index on the current page.
bool tf_rime_select_candidate_on_page(TFRimeSessionId session_id, int index);

#ifdef __cplusplus
}
#endif

#endif // TYPEFLOW_RIME_SHIM_H
