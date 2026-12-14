// Local ABI fixture for test_desktop.py. Never loads the Steam client.
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int32_t score;
static float speed;
static int callbacks;
static uint8_t active = 1;

static void record(const char *event) {
    FILE *f = fopen(getenv("PEN_TEST_LOG"), "a");
    if (!f) abort();
    fprintf(f, "%s\n", event);
    fclose(f);
}

int SteamAPI_InitFlat(char *error) {
    record("init");
    return getenv("PEN_TEST_REFUSE") != NULL;
}
void SteamAPI_Shutdown(void) { record("shutdown"); }
int SteamAPI_GetHSteamPipe(void) { return 7; }
void SteamAPI_ManualDispatch_Init(void) { record("dispatch"); }
void SteamAPI_ManualDispatch_RunFrame(int pipe) {
    if (pipe != 7) abort();
    if (!callbacks) callbacks = 1;
}
struct callback { int user, id; uint8_t *data; int size; };
bool SteamAPI_ManualDispatch_GetNextCallback(int pipe, struct callback *msg) {
    if (callbacks == 2) abort();
    if (callbacks != 1) return false;
    *msg = (struct callback){1, 331, &active, 1};
    callbacks = 2;
    return true;
}
void SteamAPI_ManualDispatch_FreeLastCallback(int pipe) {
    if (callbacks != 2) abort();
    callbacks = 3;
    record("free");
}
void *SteamAPI_SteamUserStats_v013(void) { return &score; }
void *SteamAPI_SteamFriends_v018(void) { return &speed; }
bool SteamAPI_ISteamUserStats_SetAchievement(void *p, const char *name) {
    return p == &score && !strcmp(name, "A");
}
bool SteamAPI_ISteamUserStats_ClearAchievement(void *p, const char *name) {
    return p == &score && !strcmp(name, "A");
}
bool SteamAPI_ISteamUserStats_SetStatInt32(void *p, const char *name, int32_t n) {
    if (p != &score || strcmp(name, "score")) return false;
    score = n;
    return true;
}
bool SteamAPI_ISteamUserStats_GetStatInt32(void *p, const char *name, int32_t *n) {
    if (p != &score || strcmp(name, "score")) return false;
    *n = score;
    return true;
}
bool SteamAPI_ISteamUserStats_SetStatFloat(void *p, const char *name, float n) {
    if (p != &score || strcmp(name, "speed")) return false;
    speed = n;
    return true;
}
bool SteamAPI_ISteamUserStats_GetStatFloat(void *p, const char *name, float *n) {
    if (p != &score || strcmp(name, "speed")) return false;
    *n = speed;
    return true;
}
bool SteamAPI_ISteamUserStats_StoreStats(void *p) {
    record("store");
    return true;
}
bool SteamAPI_ISteamFriends_SetRichPresence(void *p, const char *key, const char *value) {
    return p == &speed && !strcmp(key, "λ🙂") && !strcmp(value, "東京");
}
void SteamAPI_ISteamFriends_ClearRichPresence(void *p) { record("clear"); }

// The SDK packs action data at byte alignment on Linux.
#pragma pack(push, 1)
struct analog { int mode; float x, y; bool active; };
struct digital { bool held, active; };
#pragma pack(pop)
static int frame;
static uint64_t active_set;
void *SteamAPI_SteamInput_v006(void) { return &frame; }
bool SteamAPI_ISteamInput_Init(void *p, bool manual) { return p == &frame && !manual; }
bool SteamAPI_ISteamInput_Shutdown(void *p) { record("input shutdown"); return true; }
bool SteamAPI_ISteamInput_SetInputActionManifestFilePath(void *p, const char *path) {
    return true;
}
void SteamAPI_ISteamInput_RunFrame(void *p, bool reserved) { ++frame; }
int SteamAPI_ISteamInput_GetConnectedControllers(void *p, uint64_t *handles) {
    handles[0] = 77;
    handles[1] = 99;
    return frame < 3 ? 2 : 0;
}
uint64_t SteamAPI_ISteamInput_GetActionSetHandle(void *p, const char *name) {
    return !strcmp(name, "Play") ? 123 : 0;
}
void SteamAPI_ISteamInput_ActivateActionSet(void *p, uint64_t pad, uint64_t set) {
    active_set = set;
}
uint64_t SteamAPI_ISteamInput_GetDigitalActionHandle(void *p, const char *name) {
    return !strcmp(name, "Jump") ? 10 : 0;
}
uint64_t SteamAPI_ISteamInput_GetAnalogActionHandle(void *p, const char *name) {
    return !strcmp(name, "Move") ? 11 : 0;
}
struct digital SteamAPI_ISteamInput_GetDigitalActionData(void *p, uint64_t pad, uint64_t action) {
    return (struct digital){pad == 99, active_set == 123 && action == 10};
}
struct analog SteamAPI_ISteamInput_GetAnalogActionData(void *p, uint64_t pad, uint64_t action) {
    return (struct analog){6, pad == 77 ? 0.625f : -0.5f, pad == 99 ? -0.75f : 0.5f,
                           active_set == 123 && action == 11};
}
int SteamAPI_ISteamInput_GetDigitalActionOrigins(void *p, uint64_t pad, uint64_t set,
                                                uint64_t action, int *out) {
    *out = 5;
    return pad == 77 && set == 123 && action == 10;
}
int SteamAPI_ISteamInput_GetAnalogActionOrigins(void *p, uint64_t pad, uint64_t set,
                                               uint64_t action, int *out) {
    *out = 6;
    return pad == 77 && set == 123 && action == 11;
}
const char *SteamAPI_ISteamInput_GetGlyphForActionOrigin_Legacy(void *p, int origin) {
    return origin == 5 ? "A.png" : "軸.png";
}
bool SteamAPI_ISteamInput_ShowBindingPanel(void *p, uint64_t pad) { return pad == 77; }
