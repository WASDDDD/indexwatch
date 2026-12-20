#ifndef IndexWatchRust_h
#define IndexWatchRust_h

#include <stdlib.h>

char *iw_run(const char *argv_json);
char *iw_parse(const char *plist_path);
char *iw_alerts(const char *plist_path, const char *prev_state_path, double now_unix);
char *iw_pipeline(void);
char *iw_history_record(const char *plist_path, const char *jsonl_path);
char *iw_history_info(const char *jsonl_path);
char *iw_history_export_csv(const char *jsonl_path, const char *csv_path);
char *iw_history_clear(const char *jsonl_path);
char *iw_dir_scan(const char *dir, int max_depth, int max_entries, const char *prev_path);
char *iw_plist_dump(const char *path, int max_entries);
char *iw_read_text(const char *path, int max_bytes);
char *iw_zip_pack(const char *paths_json, const char *dest);
void iw_free(char *p);
char *iw_version(void);

#endif
