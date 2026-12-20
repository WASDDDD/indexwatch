#ifndef IndexWatchRust_h
#define IndexWatchRust_h

#include <stdlib.h>

char *iw_run(const char *argv_json);
char *iw_parse(const char *plist_path);
char *iw_alerts(const char *plist_path, const char *prev_state_path, double now_unix);
char *iw_pipeline(void);
void iw_free(char *p);
char *iw_version(void);

#endif
