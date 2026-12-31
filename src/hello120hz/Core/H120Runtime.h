#pragma once
#include <stdbool.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
uint32_t H120ConfiguredFPS(void);
bool H120FeatureEnabled(void);
bool H120DebugLogEnabled(void);
bool H120CFRDuplicateEnabled(void);
void H120ReloadPreferencesNow(void);
int H120PreferenceSource(void);
bool H120PreferencesReadable(void);
#ifdef __cplusplus
}
#endif
